import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeUnifiedChatGPTAccountTests: XCTestCase {
    func testFirstLaunchMigrationCasesNeverOpenBrowserOrDeleteSavedAccount() async throws {
        for (fusion, legacy, expected) in [(true, true, true), (true, false, false), (false, true, false), (false, false, false)] {
            let fixture = UnifiedAccountFixture(saved: fusion)
            let store = fixture.store()
            let old = NativeCodexSubscriptionStore(factory: { UnifiedAccount(existing: legacy) }, openBrowser: { _ in XCTFail("Unexpected browser"); return false })
            store.startUnifiedMigration(legacy: old)
            try await settle { !store.busy && store.mergedState != .checking }
            XCTAssertEqual(store.activeMergedRegistrationID != nil, expected)
            XCTAssertEqual(store.mergedState, expected ? .connected(plan: nil) : (fusion || legacy ? .signInAgain : .disconnected))
            XCTAssertEqual(fixture.acknowledged, expected ? 1 : 0)
            XCTAssertEqual(fixture.deleted, 0)
            XCTAssertFalse(old.isConnected)
            await store.cancelSignIn()
        }
    }

    func testExplicitConnectAdmitsSingleSavedAccountAndPersistsExactRegistration() async throws {
        let fixture = UnifiedAccountFixture(saved: true), store = fixture.store()
        let legacy = NativeCodexSubscriptionStore(factory: { UnifiedAccount(existing: false) }, openBrowser: { _ in false })
        store.startUnifiedMigration(legacy: legacy)
        try await settle { !store.busy && store.mergedState == .signInAgain }
        XCTAssertNil(store.connection(for: fixture.id))
        store.connectMerged()
        try await settle { !store.busy && store.activeMergedRegistrationID != nil }
        XCTAssertEqual(store.activeMergedRegistrationID, fixture.id)
        XCTAssertEqual(fixture.acknowledged, 1)
        await store.cancelSignIn()
    }

    func testAcknowledgedRestoreDoesNotProbeLegacyAndAuthenticationFailureClosesRoute() async throws {
        let fixture = UnifiedAccountFixture(saved: true, acknowledged: true), store = fixture.store()
        let legacy = NativeCodexSubscriptionStore(factory: { XCTFail("Legacy must not restore again"); throw NativeChatGPTConnectionError.unavailable }, openBrowser: { _ in false })
        store.startUnifiedMigration(legacy: legacy)
        try await settle { !store.busy && store.activeMergedRegistrationID != nil }
        let account = try XCTUnwrap(fixture.lastAccount)
        await account.failAuthentication()
        store.subscription?.loadModels()
        try await settle { store.activeMergedRegistrationID == nil }
        XCTAssertEqual(store.mergedState, .signInAgain)
        XCTAssertNil(store.connection(for: fixture.id))
        await store.cancelSignIn()
    }

    func testDurableLegacyPinSurvivesRetirementAndReplacement() async throws {
        let root = try disposablePath("fusion-unified-metadata")
        let lease = try NativeChatGPTNamespaceLease(rootURL: root)
        defer { XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled) }
        let metadata = NativeChatGPTRegistrationStore(lease: lease)
        let first = try await metadata.createRegistration()
        _ = try await metadata.markActive(id: first.id)
        let before = try Data(contentsOf: root.appendingPathComponent(NativeChatGPTRegistrationStore.fileName))
        let pin = try await metadata.acknowledgeUnifiedChatGPT(id: first.id)
        XCTAssertEqual(pin, first.id)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(NativeChatGPTRegistrationStore.fileName)), before,
                       "Automatic migration must preserve the old build's registration envelope")
        _ = try await metadata.markRetired(id: first.id)
        let second = try await metadata.createRegistration()
        _ = try await metadata.markActive(id: second.id)
        let original = try await metadata.acknowledgeUnifiedChatGPT(id: second.id)
        XCTAssertEqual(original, first.id)
        let snapshot = try await metadata.load()
        XCTAssertEqual(snapshot?.entry.id, second.id)
        XCTAssertEqual(snapshot?.legacyMigrationRegistrationID, first.id)
        XCTAssertEqual(snapshot?.entry.unifiedChatGPT, true)
    }

    func testAuthenticationRejectionPersistsAndExplicitReauthorizationRetainsIdentity() async throws {
        let source = try NativeChatGPTSessionFixture()
        let identity = try await source.signIn()
        let id = UUID(), host = "urn:uuid:45D47790-8C43-4C3D-A09D-749FD314DBA2"
        let backend = UnifiedVault(), clock = source.clock
        let vault = NativeChatGPTCredentialVault(backend: backend, now: { clock.now() })
        try vault.save(NativeChatGPTCredentialRecord(registrationID: id, hostID: host,
            credentials: XCTUnwrap(source.persistence.saved)))
        func session(_ opening: NativeChatGPTAccountSession.Opening) throws -> NativeChatGPTAccountSession {
            try NativeChatGPTAccountSession(client: source.client, catalog: NativeChatGPTCatalogClient(transport: source.transport),
                registrationID: id, hostID: host, vault: vault, opening: opening, checkOwnership: {}, now: { clock.now() })
        }
        let restored = try session(.restore)
        await restored.authenticationRejected()
        XCTAssertEqual(try vault.load(registrationID: id, expectedHostID: host)?.phase, .authorizationRequired)
        try await restored.retire()
        let again = try session(.restore)
        let state = await again.state
        XCTAssertEqual(state, .authorizationRequired)
        try await again.retire()
        let reauthorizing = try session(.reauthorize)
        do { _ = try await reauthorizing.begin(source.attempt()); XCTFail("Unbound authorization accepted") } catch {}
        let attempt = try NativeChatGPTAuthorizationAttempt(hostID: host, redirectURI: source.redirect,
            state: source.state, nonce: source.nonce, codeVerifier: source.verifier,
            expectedIdentity: identity, expiresAt: clock.now().addingTimeInterval(300))
        _ = try await reauthorizing.begin(attempt)
        await source.transport.holdNext(path: "/keys")
        let completing = Task { try await reauthorizing.complete(callback: source.callback()) }
        await source.transport.waitUntilHeld()
        let pending = try XCTUnwrap(vault.load(registrationID: id, expectedHostID: host))
        XCTAssertEqual(pending.phase, .reauthorizationPending)
        XCTAssertEqual(pending.identity, identity)
        XCTAssertThrowsError(try session(.reauthorize))
        await source.transport.release()
        let result = try await completing.value
        XCTAssertEqual(result, identity)
        XCTAssertEqual(try vault.load(registrationID: id, expectedHostID: host)?.phase, .ready)
        try await reauthorizing.retire()
    }

    func testAuthenticationRejectionOnTextAndWorkspaceReturnsSharedAccountFailure() async throws {
        for workspace in [false, true] {
            let fixture = try NativeChatGPTSessionFixture()
            _ = try await fixture.signIn()
            let session = fixture.session
            let account = NativeChatGPTCodexAccount(session: session, checkOwnership: {},
                retireOwner: { do { try await session.retire(); return .settled } catch { return .ownershipUnknown } },
                makeLaunch: { _, _, _ in throw NativeCodexTransportError.signedOut })
            try await account.prepare()
            let run: NativeCodexPreparedAccountRun
            if workspace {
                let grant = try NativeWorkspaceRunBinding(configuration: .init(grantID: UUID().uuidString.lowercased(),
                    tools: ["readFile"])) { _, _ in .init(success: true, output: "unused") }
                let binding = NativeSubscriptionRunBinding(requestID: UUID().uuidString,
                    subscriptionConnectionID: UUID().uuidString, workspace: grant, isCurrent: { true })
                run = try await account.preparedWorkspaceEvents(model: "new-model", reasoningEffort: nil,
                    transcript: "synthetic", binding: binding, timeout: .seconds(5), admission: .init())
            } else {
                run = try await account.preparedTextEvents(model: "new-model", reasoningEffort: nil,
                    transcript: "synthetic", timeout: .seconds(5), admission: .init())
            }
            do { for try await _ in run.events {}; XCTFail("Authentication failure was ignored") }
            catch { XCTAssertTrue(error is NativeChatGPTAccountUnavailableError) }
            let settled = await run.waitForSettlement()
            XCTAssertEqual(settled, .settled)
            let state = await session.state
            XCTAssertEqual(state, .authorizationRequired)
            let stopped = await account.disconnectState()
            XCTAssertEqual(stopped, .settled)
        }
    }

    func testPendingAndQuitDuringMigrationNeverPublishAuthority() async throws {
        for quitting in [false, true] {
            let gate = UnifiedMigrationGate()
            let id = UUID(), host = "urn:uuid:" + UUID().uuidString.lowercased()
            let store = NativeChatGPTConnectionStore(backend: .init(snapshot: {
                if quitting { await gate.hold() }
                return .init(hostID: host, entry: .init(id: id, status: .pending))
            }, create: { XCTFail("Unexpected registration creation"); throw NativeChatGPTConnectionError.unavailable },
            account: { _, _, _ in XCTFail("Pending registration became an account"); throw NativeChatGPTConnectionError.unavailable },
            signOut: { _, _ in XCTFail("Migration signed out") }), openBrowser: { _ in XCTFail("Migration opened browser"); return false })
            let legacy = NativeCodexSubscriptionStore(factory: { UnifiedAccount(existing: false) }, openBrowser: { _ in false })
            store.startUnifiedMigration(legacy: legacy)
            XCTAssertNil(store.activeMergedRegistrationID)
            if quitting {
                while !(await gate.entered) { await Task.yield() }
                let quit = try XCTUnwrap(store.prepareForNativeQuit())
                XCTAssertTrue(quit.freeze())
                let drain = Task { await quit.drain() }
                await gate.release()
                let settled = await drain.value
                XCTAssertTrue(settled)
                XCTAssertNil(store.activeMergedRegistrationID)
                quit.cancel()
            } else {
                try await settle { !store.busy }
                XCTAssertEqual(store.mergedState, .signInAgain)
                XCTAssertEqual(store.registrationID, id)
                XCTAssertNil(store.connection(for: id))
            }
        }
    }

    func testExplicitDisconnectRevokesKnownRejectedCredentialsButRetainsUncertainRecords() async throws {
        for uncertain in [false, true] {
            let source = try NativeChatGPTSessionFixture()
            _ = try await source.signIn()
            let root = try disposablePath("fusion-unified-signout")
            let clock = source.clock, backend = UnifiedVault()
            let vault = NativeChatGPTCredentialVault(backend: backend, now: { clock.now() })
            let services = NativeChatGPTConnectionServices(rootURL: root, transport: source.transport, vault: vault, now: { clock.now() })
            let registration = try await services.createRegistration()
            let lease = try NativeChatGPTNamespaceLease(rootURL: root, createRoot: false)
            _ = try await NativeChatGPTRegistrationStore(lease: lease).markActive(id: registration.creation.id)
            XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
            let record = try NativeChatGPTCredentialRecord(registrationID: registration.creation.id,
                hostID: registration.creation.hostID, credentials: XCTUnwrap(source.persistence.saved))
                .markPending(uncertain ? .rotationPending : .authorizationRequired)
            try vault.save(record)
            let before = try record.encoded()
            if uncertain {
                do {
                    try await services.signOut(expectedHostID: registration.creation.hostID, registrationID: registration.creation.id)
                    XCTFail("Uncertain credentials were removed")
                } catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .cleanupIncomplete) }
                let retained = try XCTUnwrap(vault.load(registrationID: registration.creation.id, expectedHostID: registration.creation.hostID))
                XCTAssertEqual(try retained.encoded(), before)
            } else {
                try await services.signOut(expectedHostID: registration.creation.hostID, registrationID: registration.creation.id)
                XCTAssertNil(try vault.load(registrationID: registration.creation.id, expectedHostID: registration.creation.hostID))
                let snapshot = try await services.snapshot()
                XCTAssertEqual(snapshot?.entry.status, .retired)
            }
            let requests = await source.transport.requests
            XCTAssertEqual(requests.filter { $0.url?.path == "/revoke" }.count, uncertain ? 0 : 1)
        }
    }

    func testCancelAndQuitDrainBlockedMigrationAccountBeforeJoiningOuterWork() async throws {
        for legacyBlocked in [false, true] {
            for quitting in [false, true] {
                let gate = UnifiedMigrationGate()
                let fixture = UnifiedAccountFixture(saved: true, acknowledged: !legacyBlocked,
                    readGate: legacyBlocked ? nil : gate)
                let store = fixture.store()
                let legacy = NativeCodexSubscriptionStore(factory: {
                    UnifiedAccount(existing: true, readGate: legacyBlocked ? gate : nil)
                }, openBrowser: { _ in false })
                store.startUnifiedMigration(legacy: legacy)
                while !(await gate.entered) { await Task.yield() }
                let quit = quitting ? try XCTUnwrap(store.prepareForNativeQuit()) : nil
                if let quit { XCTAssertTrue(quit.freeze()) }
                let drain = Task { @MainActor in
                    if let quit { return await quit.drain() }
                    await store.cancelSignIn(); return true
                }
                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                while !(await gate.released), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                let accountWasDrained = await gate.released
                // Bound the RED failure without leaving a suspended fixture task behind.
                await gate.release()
                let settled = await drain.value
                XCTAssertTrue(accountWasDrained, "Outer join must not block the original account's cancellation drain")
                XCTAssertTrue(settled)
                XCTAssertNil(store.activeMergedRegistrationID)
                quit?.cancel()
            }
        }
    }

    /// 57D, written after the fix: the merged section names which old connection
    /// failed the first-launch merge, as a fixed code with no account data.
    func testMigrationFailureNamesTheOldConnectionWithAFixedCode() async throws {
        let cases: [(fusionFails: Bool, legacy: @Sendable () async throws -> any NativeCodexAccountConnecting, code: String)] = [
            (false, { throw NativeChatGPTAccountUnavailableError() }, "[chatgpt-migration-codex-"),
            (true, { UnifiedAccount(existing: true) }, "[chatgpt-migration-chatgpt-in-fusion-")
        ]
        for (fusionFails, legacyFactory, code) in cases {
            let fixture = UnifiedAccountFixture(saved: true, failAccount: fusionFails), store = fixture.store()
            let legacy = NativeCodexSubscriptionStore(factory: legacyFactory, openBrowser: { _ in XCTFail("Unexpected browser"); return false })
            store.startUnifiedMigration(legacy: legacy)
            try await settle { !store.busy && store.mergedState != .checking }
            XCTAssertEqual(store.mergedState, .signInAgain, code)
            XCTAssertNil(store.activeMergedRegistrationID, code)
            let message = try XCTUnwrap(store.connectionDiagnostic?.message, code)
            XCTAssertTrue(message.contains(code), message)
            XCTAssertTrue(store.status?.contains(code) == true, store.status ?? "no status")
            XCTAssertFalse(message.contains(fixture.id.uuidString), message)
            XCTAssertFalse(message.lowercased().contains(fixture.id.uuidString.lowercased()), message)
            XCTAssertFalse(message.contains(fixture.host), message)
            XCTAssertEqual(fixture.deleted, 0, code)
            await store.cancelSignIn()
        }
    }

    private func settle(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Unified account did not settle"); throw NativeChatGPTConnectionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

@MainActor private final class UnifiedAccountFixture {
    let id = UUID(), host = "urn:uuid:" + UUID().uuidString.lowercased()
    let saved: Bool, admitted: Bool, failAccount: Bool
    let readGate: UnifiedMigrationGate?
    var acknowledged = 0, deleted = 0
    var lastAccount: UnifiedAccount?
    init(saved: Bool, acknowledged: Bool = false, readGate: UnifiedMigrationGate? = nil, failAccount: Bool = false) {
        self.saved = saved; self.admitted = acknowledged; self.readGate = readGate; self.failAccount = failAccount
    }
    func store() -> NativeChatGPTConnectionStore {
        NativeChatGPTConnectionStore(backend: .init(snapshot: { [self] in
            await MainActor.run { saved ? .init(hostID: host, entry: .init(id: id, status: .active, unifiedChatGPT: admitted ? true : nil), legacyMigrationRegistrationID: admitted ? id : nil) : nil }
        }, create: { throw NativeChatGPTConnectionError.unavailable }, account: { [self] host, id, permit in
            try await MainActor.run {
                guard host == self.host, id == self.id, permit == nil else { throw NativeChatGPTConnectionError.changedRegistration }
                if failAccount { throw NativeChatGPTAccountUnavailableError() }
                let account = UnifiedAccount(existing: true, readGate: readGate); lastAccount = account; return account
            }
        }, signOut: { [self] _, _ in await MainActor.run { deleted += 1 } }, acknowledgeMerged: { [self] host, id in
            try await MainActor.run {
                guard host == self.host, id == self.id else { throw NativeChatGPTConnectionError.changedRegistration }
                acknowledged += 1
                return id
            }
        }), openBrowser: { _ in XCTFail("Unexpected browser"); return false })
    }
}

private actor UnifiedAccount: NativeCodexAccountConnecting {
    private let fixture: FakeAccountClient
    private var failed = false
    private let readGate: UnifiedMigrationGate?
    init(existing: Bool, readGate: UnifiedMigrationGate? = nil) {
        fixture = FakeAccountClient(existing: existing, plan: nil); self.readGate = readGate
    }
    func failAuthentication() { failed = true }
    func prepare() async throws { await fixture.prepare() }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { await fixture.events() }
    func readAccount() async throws -> NativeCodexAccountSummary? {
        await readGate?.hold()
        return await fixture.readAccount()
    }
    func login() async throws -> NativeCodexLoginChallenge { XCTFail("Migration never authorizes"); return try await fixture.login() }
    func cancelLogin(id: String) async { await fixture.cancelLogin(id: id) }
    func models() async throws -> [NativeCodexModel] {
        if failed { throw NativeChatGPTAccountUnavailableError() }
        return try await fixture.models()
    }
    var cleanupState: NativeRuntimeCleanupState { get async { await fixture.cleanupState } }
    func disconnect() async -> Bool { await fixture.disconnect() }
    func disconnectState() async -> NativeRuntimeCleanupState {
        await readGate?.release()
        _ = await fixture.disconnect(); return await fixture.cleanupState
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { await disconnectState() }
}

private final class UnifiedVault: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func remove(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private actor UnifiedMigrationGate {
    private(set) var entered = false
    private(set) var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async {
        entered = true
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
