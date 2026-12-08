import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeChatGPTCatalogRefreshLifecycleTests: XCTestCase {
    func testTerminalRefreshRetiresPublishedCatalogAndRetainsProtectedState() async throws {
        for failure in RefreshFixture.Failure.allCases {
            let fixture = try await RefreshFixture()
            let store = fixture.store()
            store.reconnectSavedAccount()
            try await settle { store.hasLoadedModels && !store.loadingModels }
            XCTAssertNotNil(store.chatAdmissionID)
            XCTAssertEqual(store.models.map(\.id), ["new-model"])

            await fixture.expire(with: failure)
            store.loadModels()
            try await assertUnavailable(store, fixture: fixture, failure: failure, phase: .catalog)
        }
    }

    func testTerminalSendDiscoveryRetiresWithoutLaunchingOrReauthorizing() async throws {
        for failure in RefreshFixture.Failure.allCases {
            let fixture = try await RefreshFixture()
            let store = fixture.store()
            store.reconnectSavedAccount()
            try await settle { store.hasLoadedModels && !store.loadingModels }
            let request = try NativeRuntimeGenerateRequest(prompt: "fixture only",
                provider: .init(kind: .codex, providerId: "codex", modelId: "new-model", baseUrl: ""),
                timeout: .seconds(5), subscriptionConnectionID: try XCTUnwrap(store.chatAdmissionID))
            await fixture.expire(with: failure)
            do {
                for try await _ in store.makeChatRuntime().events(for: request) {
                    XCTFail("Unavailable account published a run event")
                }
                XCTFail("Unavailable account completed a turn")
            } catch {
                XCTAssertEqual(error as? NativeRuntimeError,
                    .invalidRequest(NativeChatGPTAccountUnavailableError.message))
            }
            try await assertUnavailable(store, fixture: fixture, failure: failure, phase: .reply)
        }
    }

    func testTerminalRenewalDuringRunPreparationUsesTheSameFailureHandoff() async throws {
        let fixture = try await RefreshFixture()
        try await fixture.account.prepare()
        _ = try await fixture.account.models()
        await fixture.expire(with: .rejected)
        let run = try await fixture.account.preparedTextEvents(model: "new-model", reasoningEffort: nil,
            transcript: "fixture only", timeout: .seconds(5), admission: .init())
        do {
            for try await _ in run.events { XCTFail("Unavailable account published a run event") }
            XCTFail("Unavailable account completed a turn")
        } catch {
            XCTAssertEqual((error as? NativeChatGPTAccountUnavailableError)?.diagnosticCategory,
                           .authorizationRejected)
        }
        let settlement = await run.waitForSettlement()
        XCTAssertEqual(settlement, .settled)
        let retired = await fixture.account.disconnectState()
        XCTAssertEqual(retired, .settled)
        XCTAssertEqual(try fixture.record()?.phase, .authorizationRequired)
    }

    func testTransientCatalogFailureKeepsConnectionAndAllowsThrottledRetry() async throws {
        let fixture = try await RefreshFixture()
        let store = fixture.store()
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        let ticket = try XCTUnwrap(store.chatAdmissionID)
        await fixture.transport.failNextCatalog()
        let now = Date(timeIntervalSince1970: 4_102_444_800)
        store.refreshModelsIfStale(now: now)
        try await settle { !store.loadingModels }
        XCTAssertEqual(store.modelStatus, NativeChatGPTCatalogFailure.transport.message)
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(store.chatAdmissionID, ticket)
        XCTAssertEqual(store.models.map(\.id), ["new-model"])
        XCTAssertTrue(store.hasLoadedModels)
        let failedCalls = await fixture.transport.catalogCalls
        store.refreshModelsIfStale(now: now.addingTimeInterval(299))
        let throttledCalls = await fixture.transport.catalogCalls
        XCTAssertEqual(throttledCalls, failedCalls)
        store.refreshModelsIfStale(now: now.addingTimeInterval(300))
        try await settle { !store.loadingModels }
        XCTAssertNil(store.modelStatus)
        XCTAssertEqual(store.chatAdmissionID, ticket)
        let retriedCalls = await fixture.transport.catalogCalls
        XCTAssertEqual(retriedCalls, failedCalls + 1)
        let result = await store.disconnectState()
        XCTAssertEqual(result, .settled)
    }

    func testHTTPFailureIsVisibleWithoutReauthorizationOrImplicitRetry() async throws {
        let fixture = try await RefreshFixture()
        let store = fixture.store()
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        let ticket = try XCTUnwrap(store.chatAdmissionID)
        let before = try XCTUnwrap(fixture.record()).encoded()
        let authCalls = await fixture.source.transport.requests.count
        let catalogCalls = await fixture.transport.catalogCalls
        await fixture.transport.rejectNextCatalog(status: 403)
        store.loadModels()
        try await settle { !store.loadingModels }
        XCTAssertEqual(store.modelStatus,
            "ChatGPT model catalog request failed (HTTP 403). Account state was retained.")
        XCTAssertTrue(store.isConnected)
        XCTAssertEqual(store.chatAdmissionID, ticket)
        XCTAssertEqual(store.models.map(\.id), ["new-model"])
        XCTAssertEqual(try fixture.record()?.encoded(), before)
        let currentAuthCalls = await fixture.source.transport.requests.count
        let currentCatalogCalls = await fixture.transport.catalogCalls
        XCTAssertEqual(currentAuthCalls, authCalls)
        XCTAssertEqual(currentCatalogCalls, catalogCalls + 1)
        let result = await store.disconnectState()
        XCTAssertEqual(result, .settled)
    }

    func testCatalogUnauthorizedRetiresAuthorityWithoutStartingAnotherAuthorization() async throws {
        let fixture = try await RefreshFixture()
        let store = fixture.store()
        store.reconnectSavedAccount()
        try await settle { store.hasLoadedModels && !store.loadingModels }
        let initialAuthorizationCount = await fixture.source.transport.requests.count
        await fixture.transport.rejectNextCatalog(status: 401)
        store.loadModels()
        try await settle { if case .failed = store.state { return true }; return false }
        XCTAssertNil(store.chatAdmissionID)
        XCTAssertFalse(store.isConnected)
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertEqual(store.connectionDiagnostic, .init(phase: .catalog, category: .authorizationRejected))
        XCTAssertEqual(try fixture.record()?.phase, .authorizationRequired)
        let finalAuthorizationCount = await fixture.source.transport.requests.count
        XCTAssertEqual(finalAuthorizationCount, initialAuthorizationCount)
    }

    private func assertUnavailable(_ store: NativeCodexSubscriptionStore, fixture: RefreshFixture,
                                   failure: RefreshFixture.Failure,
                                   phase: NativeChatGPTConnectionDiagnostic.Phase) async throws {
        try await settle { if case .failed = store.state { return true }; return false }
        XCTAssertEqual(store.state, .failed(NativeChatGPTAccountUnavailableError.message))
        let category: NativeChatGPTConnectionDiagnostic.Category
        let expectedPhase: NativeChatGPTCredentialRecord.Phase
        switch failure {
        case .rejected: category = .authorizationRejected; expectedPhase = .authorizationRequired
        case .uncertain: category = .uncertainRefresh; expectedPhase = .rotationPending
        case .persistence: category = .cleanupIncomplete; expectedPhase = .ready
        }
        XCTAssertEqual(store.connectionDiagnostic, .init(phase: phase, category: category))
        XCTAssertNil(store.chatAdmissionID)
        XCTAssertFalse(store.isConnected)
        XCTAssertFalse(store.hasLoadedModels)
        XCTAssertTrue(store.models.isEmpty)
        XCTAssertEqual(store.cleanupState, .settled)
        let before = try XCTUnwrap(fixture.record())
        XCTAssertEqual(before.phase, expectedPhase)
        let requests = await fixture.source.transport.requests
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
        XCTAssertEqual(requests.filter { $0.url == NativeChatGPTProtocolClient.tokenURL }.count,
                       failure == .persistence ? 1 : 2)
        store.refreshModelsIfStale(now: Date().addingTimeInterval(600))
        store.loadModels()
        let afterRequests = await fixture.source.transport.requests
        XCTAssertEqual(afterRequests.count, requests.count)
        XCTAssertEqual(try fixture.record()?.encoded(), try before.encoded())
    }

    private func settle(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeChatGPTSessionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private struct RefreshFixture {
    enum Failure: CaseIterable { case rejected, uncertain, persistence }
    let source: NativeChatGPTSessionFixture
    let backend: RefreshMemoryKeychain
    let vault: NativeChatGPTCredentialVault
    let transport: RefreshCatalogTransport
    let account: NativeChatGPTCodexAccount
    let registration = UUID()
    let host = "urn:uuid:45D47790-8C43-4C3D-A09D-749FD314DBA2"

    init() async throws {
        let source = try NativeChatGPTSessionFixture()
        self.source = source
        _ = try await source.signIn()
        let backend = RefreshMemoryKeychain()
        self.backend = backend
        let vault = NativeChatGPTCredentialVault(backend: backend, now: { source.clock.now() })
        self.vault = vault
        try vault.save(NativeChatGPTCredentialRecord(registrationID: registration, hostID: host,
            credentials: try XCTUnwrap(source.persistence.saved)))
        let transport = RefreshCatalogTransport(source.transport)
        self.transport = transport
        let session = try NativeChatGPTAccountSession(client: source.client,
            catalog: NativeChatGPTCatalogClient(transport: transport), registrationID: registration,
            hostID: host, vault: vault, opening: .restore, checkOwnership: {}, now: { source.clock.now() })
        account = NativeChatGPTCodexAccount(session: session, checkOwnership: {}, retireOwner: {
            do { try await session.retire(); return .settled }
            catch { return .ownershipUnknown }
        }, makeLaunch: { _, _, _ in
            XCTFail("Catalog failure launched a child")
            throw NativeCodexTransportError.invalidRequest
        })
    }
    @MainActor func store() -> NativeCodexSubscriptionStore {
        NativeCodexSubscriptionStore(factory: { [account] in account },
            openBrowser: { _ in XCTFail("Refresh opened authorization"); return false })
    }
    func expire(with failure: Failure) async {
        source.clock.advance(61)
        switch failure {
        case .rejected: await source.transport.rejectTokenRequest()
        case .uncertain: await source.transport.failTokenRequest()
        case .persistence: backend.failWrites = true
        }
    }
    func record() throws -> NativeChatGPTCredentialRecord? {
        try vault.load(registrationID: registration, expectedHostID: host)
    }
}

private actor RefreshCatalogTransport: NativeHTTPTransport {
    let source: SessionTransport
    private var shouldFail = false
    private var rejectedStatus: Int?
    private(set) var catalogCalls = 0
    init(_ source: SessionTransport) { self.source = source }
    func failNextCatalog() { shouldFail = true }
    func rejectNextCatalog(status: Int) { rejectedStatus = status }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        catalogCalls += 1
        if shouldFail { shouldFail = false; throw NativeChatGPTSessionError.requestFailed }
        if let status = rejectedStatus {
            rejectedStatus = nil
            return NativeHTTPResult(statusCode: status, url: NativeChatGPTCatalogClient.endpoint,
                mimeType: "application/json", data: Data("synthetic server detail must not reach UI".utf8))
        }
        return try await source.send(request, maximumResponseBytes: maximumResponseBytes)
    }
}

private final class RefreshMemoryKeychain: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var failure = false
    var failWrites: Bool {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws {
        try lock.withLock {
            guard !failure else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
            values[account] = data
        }
    }
    func remove(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}
