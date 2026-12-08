import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeCodexSubscriptionStoreTests: XCTestCase {
    func testConstructionDoesNotReadAccountOrOpenBrowser() async throws {
        let fake = FakeAccountClient()
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        XCTAssertEqual(store.state, .disconnected)
        let calls = await fake.calls; XCTAssertTrue(calls.isEmpty)
    }
    func testConnectUsesExactLoginCompletionThenReadbackAndDisconnectDoesNotLogout() async throws {
        let fake = FakeAccountClient(); var opened: [URL] = []
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { opened.append($0); return true })
        store.connect(); try await settle { store.state == .awaitingBrowser }
        XCTAssertEqual(opened.map(\.host), ["auth.openai.com"])
        await fake.complete(id: UUID().uuidString, success: true)
        try await Task.sleep(for: .milliseconds(20)); XCTAssertEqual(store.state, .awaitingBrowser)
        await fake.complete(id: FakeAccountClient.loginID, success: true)
        try await settle { store.isConnected }
        XCTAssertEqual(store.state, .connected(plan: "plus"))
        try await settle { !store.loadingModels }
        XCTAssertEqual(store.modelNames, ["Fixture model"])
        XCTAssertTrue(store.hasLoadedModels)
        XCTAssertNil(store.modelStatus)
        await store.disconnect(); XCTAssertEqual(store.state, .disconnected)
        XCTAssertFalse(store.hasLoadedModels)
        let calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "read" }.count, 2)
        XCTAssertFalse(calls.contains("logout")); XCTAssertTrue(calls.contains("disconnect"))
    }
    func testCancelDrainsExactLoginAndLateSuccessCannotReconnect() async throws {
        let fake = FakeAccountClient()
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in true })
        store.connect(); try await settle { store.state == .awaitingBrowser }
        await store.disconnect()
        await fake.complete(id: FakeAccountClient.loginID, success: true)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(store.state, .disconnected)
        let calls = await fake.calls
        XCTAssertTrue(calls.contains("cancel:" + FakeAccountClient.loginID))
        XCTAssertTrue(calls.contains("disconnect"))
    }
    func testExistingAccountRequiresConnectAndDoesNotOpenLogin() async throws {
        let fake = FakeAccountClient(existing: true)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.connect(); try await settle { store.isConnected && !store.loadingModels }
        let calls = await fake.calls; XCTAssertEqual(calls, ["prepare", "read", "models"])
        await store.disconnect()
    }
    func testUnverifiedLoginFailureNeverClaimsConnected() async throws {
        let fake = FakeAccountClient()
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in true })
        store.connect(); try await settle { store.state == .awaitingBrowser }
        await fake.complete(id: FakeAccountClient.loginID, success: false)
        try await settle { if case .failed = store.state { return true }; return false }
        XCTAssertFalse(store.isConnected)
    }
    func testAuthorizationURLRejectsHostConfusionAndUnsafeSchemes() throws {
        for value in ["http://auth.openai.com/a", "https://auth.openai.com.evil.test/a", "https://auth.openai.com@evil.test/a",
                      "https://user@auth.openai.com/a", "file:///tmp/auth", "https://auth.openai.com:444/a", "https://auth.openai.com/a#fragment",
                      "https://AUTH.OPENAI.COM/a", "https://auth.openai.com/\\evil"] {
            XCTAssertNil(NativeCodexLoginChallenge.validatedURL(value), value)
        }
        XCTAssertNotNil(NativeCodexLoginChallenge.validatedURL("https://auth.openai.com/oauth/authorize?state=opaque"))
        XCTAssertNotNil(NativeCodexLoginChallenge.validatedURL("https://chatgpt.com/auth/login"))
    }
    func testAccountSummaryRetainsOnlyBoundedPlan() throws {
        let value = try NativeCodexAccountSummary.parse(Data(#"{"account":{"type":"chatgpt","email":"private@example.test","planType":"plus"},"requiresOpenaiAuth":true}"#.utf8))
        XCTAssertEqual(value, .init(plan: "plus"))
        XCTAssertThrowsError(try NativeCodexAccountSummary.parse(Data(#"{"account":{"type":"apiKey"}}"#.utf8)))
    }
    func testManagedAccountParserStillRejectsMissingPlan() throws {
        for payload in [#"{"account":{"type":"chatgpt"}}"#,
                        #"{"account":{"type":"chatgpt","planType":null}}"#,
                        #"{"account":{"type":"chatgpt","planType":""}}"#] {
            XCTAssertThrowsError(try NativeCodexAccountSummary.parse(Data(payload.utf8)))
        }
    }
    func testVerifiedAccountWithoutPlanHasNeutralConnectedStatus() async throws {
        let fake = FakeAccountClient(existing: true, plan: nil)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.reconnectSavedAccount()
        try await settle { store.isConnected && !store.loadingModels }
        XCTAssertEqual(store.state, .connected(plan: nil))
        XCTAssertEqual(NativeSubscriptionSettingsSection.connectionStatus(for: store.state), "Connected")
        XCTAssertEqual(NativeSubscriptionSettingsSection.connectionStatus(for: .connected(plan: "plus")), "Connected · plus")
        await store.disconnect()
    }
    func testQuitFreezesConnectionAndDrainsPendingLogin() async throws {
        let fake = FakeAccountClient()
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in true })
        store.connect(); try await settle { store.state == .awaitingBrowser }
        let preparation = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(preparation.isCurrent()); XCTAssertTrue(preparation.freeze())
        XCTAssertFalse(store.canConnect)
        let drained = await preparation.drain(); XCTAssertTrue(drained)
        XCTAssertEqual(store.state, .disconnected); XCTAssertFalse(store.canConnect)
        let calls = await fake.calls
        XCTAssertTrue(calls.contains("cancel:" + FakeAccountClient.loginID))
        XCTAssertTrue(calls.contains("disconnect"))
        preparation.cancel(); XCTAssertTrue(store.canConnect)
    }
    func testIncompleteCleanupRejectsQuitAndReconnectUntilRetryDrains() async throws {
        let fake = FakeAccountClient(existing: true, disconnectResults: [false, true])
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.connect(); try await settle { store.isConnected }
        let preparation = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain(); XCTAssertFalse(drained)
        XCTAssertTrue(store.cleanupIncomplete); XCTAssertFalse(store.canConnect)
        preparation.cancel(); store.connect()
        let heldCalls = await fake.calls
        XCTAssertEqual(heldCalls.filter { $0 == "prepare" }.count, 1)
        await store.disconnect()
        XCTAssertFalse(store.cleanupIncomplete); XCTAssertTrue(store.canConnect)
        XCTAssertEqual(store.state, .disconnected)
        let calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "disconnect" }.count, 2)
    }
    func testMissingAndUnsupportedCLIHaveBoundedActionableErrors() async throws {
        for (error, expected) in [(NativeCodexAccountLaunchError.missingCLI as Error, "missing"),
                                  (NativeCodexTransportError.unsupportedVersion as Error, "not supported")] {
            let store = NativeCodexSubscriptionStore(factory: { throw error }, openBrowser: { _ in XCTFail(); return false })
            store.connect(); try await settle { if case .failed = store.state { return true }; return false }
            guard case .failed(let message) = store.state else { return XCTFail() }
            XCTAssertTrue(message.contains(expected)); XCTAssertTrue(message.contains("Homebrew"))
            XCTAssertTrue(store.canConnect)
        }
    }
    func testAccountChangeImmediatelyInvalidatesThenDetectsSignOut() async throws {
        let fake = FakeAccountClient(existing: true, holdReadback: true)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.connect(); try await settle { store.isConnected }
        await fake.signOut()
        try await settle { store.state == .verifyingAccount }
        XCTAssertFalse(store.isConnected)
        await fake.releaseReadback()
        try await settle { if case .failed = store.state { return true }; return false }
        let calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "read" }.count, 2)
        XCTAssertFalse(calls.contains("login")); XCTAssertTrue(calls.contains("disconnect"))
    }
    func testTerminalEventStreamCannotLeaveStaleConnectedState() async throws {
        let fake = FakeAccountClient(existing: true)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.connect(); try await settle { store.isConnected }
        await fake.endEvents()
        try await settle { if case .failed = store.state { return true }; return false }
        XCTAssertFalse(store.isConnected); XCTAssertTrue(store.canConnect)
        let calls = await fake.calls; XCTAssertTrue(calls.contains("disconnect"))
    }
    func testDuplicateCompletionDuringBufferedEarlyReadbackIsConsumedOnce() async throws {
        let fake = FakeAccountClient(earlyLogin: true, holdReadback: true)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.connect(); try await settle { store.state == .verifyingAccount }
        await fake.complete(id: FakeAccountClient.loginID, success: true)
        try await Task.sleep(for: .milliseconds(20))
        let heldCalls = await fake.calls
        XCTAssertEqual(heldCalls.filter { $0 == "read" }.count, 2)
        XCTAssertEqual(store.state, .verifyingAccount)
        await fake.releaseReadback(); try await settle { store.isConnected }
        await store.disconnect()
    }
    func testAccountRefreshWaitsForModelsAndDiscardsTheirStaleResult() async throws {
        let fake = FakeAccountClient(existing: true, holdModels: true)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.connect(); try await settle { store.isConnected }
        store.loadModels()
        for _ in 0..<200 {
            if await fake.calls.contains("models") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await fake.accountChanged()
        try await settle { store.state == .verifyingAccount }
        store.loadModels()
        let heldCalls = await fake.calls
        XCTAssertEqual(heldCalls.filter { $0 == "read" }.count, 1)
        XCTAssertEqual(heldCalls.filter { $0 == "models" }.count, 1)
        await fake.releaseModels(); try await settle { store.isConnected && !store.loadingModels }
        XCTAssertEqual(store.modelNames, ["Fixture model"]); XCTAssertFalse(store.loadingModels)
        let calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "read" }.count, 2)
        await store.disconnect()
    }
    func testActivationRefreshThrottlesFailuresAndResetsAfterReconnect() async throws {
        let fake = FakeAccountClient(existing: true)
        let successor = FakeAccountClient(existing: true)
        let factory = CatalogReconnectFixture([fake, successor])
        let store = NativeCodexSubscriptionStore(factory: { try await factory.next() }, openBrowser: { _ in XCTFail(); return false })
        let now = Date(timeIntervalSince1970: 4_102_444_800)
        store.refreshModelsIfStale(now: now)
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        await fake.setModelFailure(true)
        store.refreshModelsIfStale(now: now)
        try await settle { !store.loadingModels }
        var calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "models" }.count, 2)
        XCTAssertNotNil(store.modelStatus)
        XCTAssertTrue(store.hasLoadedModels)
        store.refreshModelsIfStale(now: now.addingTimeInterval(299))
        XCTAssertFalse(store.loadingModels)
        await fake.setModelFailure(false)
        store.refreshModelsIfStale(now: now.addingTimeInterval(300))
        try await settle { !store.loadingModels }
        calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "models" }.count, 3)
        XCTAssertNil(store.modelStatus)
        await store.disconnect()
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        store.refreshModelsIfStale(now: now)
        try await settle { !store.loadingModels }
        calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "models" }.count, 3)
        let successorCalls = await successor.calls
        XCTAssertEqual(successorCalls.filter { $0 == "models" }.count, 2)
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        store.refreshModelsIfStale(now: now.addingTimeInterval(600))
        XCTAssertFalse(store.loadingModels)
        let drained = await quit.drain()
        XCTAssertTrue(drained)
    }
    func testRefreshReplacesTheOldCodexCatalogWithNewlyReportedModels() async throws {
        let fake = FakeAccountClient(existing: true)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        XCTAssertEqual(store.models.map(\.id), ["fixture-model"])
        await fake.setModels([.init(id: "current-model", displayName: "Current model", isDefault: true)])
        store.loadModels()
        try await settle { !store.loadingModels }
        XCTAssertEqual(store.models.map(\.id), ["current-model"])
        XCTAssertEqual(store.models.filter(\.isDefault).map(\.id), ["current-model"])
        let calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "models" }.count, 2)
        await store.disconnect()
    }

    func testActivationWhileCatalogBusyDoesNotConsumeRefreshInterval() async throws {
        let fake = FakeAccountClient(existing: true, holdModels: true)
        let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in XCTFail(); return false })
        store.connect()
        try await settle { store.isConnected && store.loadingModels }
        let now = Date(timeIntervalSince1970: 4_102_444_800)
        store.refreshModelsIfStale(now: now)
        // Wait until the fixture owns the response before releasing its continuation.
        for _ in 0..<200 {
            if await fake.calls.contains("models") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await fake.releaseModels()
        try await settle { !store.loadingModels }
        store.refreshModelsIfStale(now: now)
        try await settle { !store.loadingModels }
        let calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == "models" }.count, 2)
        await store.disconnect()
    }

    func testLoginCompletionRequiresJSONBoolean() throws {
        for numeric in ["0", "1"] {
            let data = Data(("{\"method\":\"account/login/completed\",\"params\":{\"loginId\":\"" + FakeAccountClient.loginID + "\",\"success\":" + numeric + "}}").utf8)
            XCTAssertThrowsError(try NativeCodexAccountEvent.decode(method: "account/login/completed", frame: data))
        }
    }
    func testTokenExchangeErrorIsClassifiedWithoutRetainingRawPayload() throws {
        let secretSentinel = "synthetic-sensitive-sentinel"
        let raw = "Token exchange error: error sending request for url (https://auth.openai.com/oauth/token?code=" + secretSentinel + ")"
        let frame = try JSONSerialization.data(withJSONObject: ["params": ["loginId": FakeAccountClient.loginID, "success": false, "error": raw]])
        let event = try NativeCodexAccountEvent.decode(method: "account/login/completed", frame: frame)
        XCTAssertEqual(event, .loginCompleted(id: FakeAccountClient.loginID, success: false, failure: .tokenExchangeTransport))
        XCTAssertFalse(String(describing: event).contains(secretSentinel))
        XCTAssertFalse(NativeCodexLoginFailure.tokenExchangeTransport.message.contains("https://"))
        XCTAssertEqual(NativeCodexLoginFailure.classify("Token exchange failed: HTTP 400 synthetic"), .tokenExchangeRejected)
        XCTAssertEqual(NativeCodexLoginFailure.classify("Token exchange failed: 401 Unauthorized"), .tokenExchangeRejected)
        XCTAssertEqual(NativeCodexLoginFailure.tokenHTTPStatus(in: "Token exchange failed: 401 Unauthorized"), 401)
        XCTAssertNil(NativeCodexLoginFailure.classify("Token exchange failed: certificate verification failed"))
        XCTAssertNil(NativeCodexLoginFailure.classify(secretSentinel))
        XCTAssertNil(NativeCodexLoginFailure.classify(String(repeating: "x", count: 16_385)))
    }
    func testFailureCategoryRequiresExactLoginAndSurvivesEarlyCompletion() async throws {
        for early in [false, true] {
            let fake = FakeAccountClient(earlyLogin: early, earlyFailure: early ? .tokenExchangeTransport : nil)
            let store = NativeCodexSubscriptionStore(factory: { fake }, openBrowser: { _ in true })
            store.connect()
            if !early {
                try await settle { store.state == .awaitingBrowser }
                await fake.complete(id: UUID().uuidString, success: false, failure: .tokenExchangeTransport)
                try await Task.sleep(for: .milliseconds(20)); XCTAssertEqual(store.state, .awaitingBrowser)
                await fake.complete(id: FakeAccountClient.loginID, success: false, failure: .tokenExchangeTransport)
            }
            try await settle { if case .failed = store.state { return true }; return false }
            XCTAssertEqual(store.state, .failed(NativeCodexLoginFailure.tokenExchangeTransport.message))
            XCTAssertFalse(store.isConnected)
        }
    }
    func testNullLoginIDAndNonStringErrorCannotAttachFailureToCurrentLogin() throws {
        for params: [String: Any] in [["loginId": NSNull(), "success": false, "error": "Token exchange failed"],
                                      ["loginId": FakeAccountClient.loginID, "success": false, "error": 1]] {
            let data = try JSONSerialization.data(withJSONObject: ["params": params])
            XCTAssertThrowsError(try NativeCodexAccountEvent.decode(method: "account/login/completed", frame: data))
        }
    }
    private func settle(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Fixture state did not settle")
    }
}

actor FakeAccountClient: NativeCodexAccountConnecting {
    static let loginID = "11111111-1111-1111-1111-111111111111"
    private(set) var calls: [String] = []
    private var signedIn: Bool
    private let accountPlan: String?
    private let earlyLogin: Bool
    private let earlyFailure: NativeCodexLoginFailure?
    private let holdReadback: Bool
    private var holdModels: Bool
    private var modelFailure = false
    private var reportedModels = [NativeCodexModel(id: "fixture-model", displayName: "Fixture model")]
    private var modelContinuation: CheckedContinuation<Void, Never>?
    private var readCount = 0
    private var disconnectResults: [Bool]
    private var cleanup: NativeRuntimeCleanupState = .pending
    private var readContinuation: CheckedContinuation<Void, Never>?
    private let stream: AsyncStream<NativeCodexAccountEvent>
    private let continuation: AsyncStream<NativeCodexAccountEvent>.Continuation
    init(existing: Bool = false, earlyLogin: Bool = false, holdReadback: Bool = false, holdModels: Bool = false, disconnectResults: [Bool] = [true], earlyFailure: NativeCodexLoginFailure? = nil, plan: String? = "plus") {
        signedIn = existing; accountPlan = plan; self.earlyLogin = earlyLogin; self.earlyFailure = earlyFailure; self.holdReadback = holdReadback; self.holdModels = holdModels; self.disconnectResults = disconnectResults
        let pair = AsyncStream<NativeCodexAccountEvent>.makeStream(); stream = pair.stream; continuation = pair.continuation
    }
    func prepare() { calls.append("prepare") }
    func events() -> AsyncStream<NativeCodexAccountEvent> { stream }
    func readAccount() async -> NativeCodexAccountSummary? {
        calls.append("read"); readCount += 1
        if holdReadback && readCount == 2 { await withCheckedContinuation { readContinuation = $0 } }
        return signedIn ? .init(plan: accountPlan) : nil
    }
    func releaseReadback() { readContinuation?.resume(); readContinuation = nil }
    func signOut() { signedIn = false; continuation.yield(.accountChanged) }
    func accountChanged() { continuation.yield(.accountChanged) }
    func endEvents() { continuation.finish() }
    func login() async throws -> NativeCodexLoginChallenge {
        calls.append("login")
        if earlyLogin {
            complete(id: Self.loginID, success: earlyFailure == nil, failure: earlyFailure)
            try await Task.sleep(for: .milliseconds(30))
        }
        return try NativeCodexLoginChallenge(data: Data(#"{"type":"chatgpt","loginId":"11111111-1111-1111-1111-111111111111","authUrl":"https://auth.openai.com/oauth/authorize?state=fixture"}"#.utf8))
    }
    func complete(id: String, success: Bool, failure: NativeCodexLoginFailure? = nil) {
        if id == Self.loginID && success { signedIn = true }
        continuation.yield(.loginCompleted(id: id, success: success, failure: failure))
    }
    func cancelLogin(id: String) { calls.append("cancel:" + id) }
    func setModelFailure(_ value: Bool) { modelFailure = value }
    func setModels(_ models: [NativeCodexModel]) { reportedModels = models }
    func models() async throws -> [NativeCodexModel] {
        calls.append("models")
        if holdModels { await withCheckedContinuation { modelContinuation = $0 } }
        if modelFailure { throw NativeCodexTransportError.malformedFrame }
        return reportedModels
    }
    func releaseModels() { holdModels = false; modelContinuation?.resume(); modelContinuation = nil }
    func disconnect() -> Bool {
        calls.append("disconnect"); releaseReadback(); releaseModels()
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

/// Each reconnect owns a new client/event stream, matching the production factory.
private actor CatalogReconnectFixture {
    private var clients: [FakeAccountClient]
    init(_ clients: [FakeAccountClient]) { self.clients = clients }
    func next() throws -> FakeAccountClient {
        guard !clients.isEmpty else { throw NativeCodexTransportError.notStarted }
        return clients.removeFirst()
    }
}
