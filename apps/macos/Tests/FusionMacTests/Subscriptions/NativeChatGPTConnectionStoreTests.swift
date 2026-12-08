import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeChatGPTConnectionStoreTests: XCTestCase {
    func testPlanNoticeAppearsOnceAfterBrowserSignInAndOnlyUntilAcknowledged() {
        var notice = NativeChatGPTPlanNotice()
        XCTAssertFalse(notice.shouldPresent(mergedState: .connected(plan: "Plus"), acknowledged: false),
                       "Restoring a saved connection must not present a sign-in notice")
        notice.observe(.awaitingBrowser)
        XCTAssertFalse(notice.shouldPresent(mergedState: .connecting, acknowledged: false))
        XCTAssertTrue(notice.shouldPresent(mergedState: .connected(plan: "Plus"), acknowledged: false))
        XCTAssertFalse(notice.shouldPresent(mergedState: .connected(plan: "Plus"), acknowledged: false),
                       "A second state update must not present it again")
        notice.observe(.awaitingBrowser)
        XCTAssertFalse(notice.shouldPresent(mergedState: .connected(plan: nil), acknowledged: true),
                       "The persisted acknowledgement suppresses future sign-ins")
    }

    func testExplicitReconnectKeepsSavedOwnerAndNeverCreatesConsent() async throws {
        let saved = snapshot(.active)
        let failed = WrapperAccount(existing: true, failurePhase: .accountCheck,
            failure: NativeCodexTransportError.invalidRequest)
        let healthy = WrapperAccount(existing: true)
        let probe = WrapperProbe(saved: saved, accounts: [failed, healthy])
        let store = makeStore(probe)
        XCTAssertFalse(store.canReconnectSavedAccount)
        store.reconnectSavedAccount()
        store.restoreOnce()
        try await settle { !store.busy && store.canReconnectSavedAccount }
        XCTAssertEqual(store.registrationID, saved.entry.id)
        let originalSubscription = try XCTUnwrap(store.subscription)
        store.reconnectSavedAccount()
        store.reconnectSavedAccount() // A second click cannot open another owner.
        try await settle { !store.busy && originalSubscription.isConnected }
        XCTAssertTrue(store.subscription === originalSubscription)
        XCTAssertFalse(store.canReconnectSavedAccount)
        XCTAssertEqual(store.status, "Connected to ChatGPT. Account plan is not reported.")
        let calls = await probe.accountCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls.allSatisfy { $0.hostID == saved.hostID && $0.id == saved.entry.id && $0.permit == nil })
        let counts = await probe.counts
        XCTAssertEqual(counts, [1, 0, 2, 0])
        for account in [failed, healthy] {
            let events = await account.fixture.calls
            XCTAssertFalse(events.contains("login"))
        }
        await store.cancelSignIn()
    }

    func testExplicitReconnectRefusesQuitAndPendingRegistration() async throws {
        for status: NativeChatGPTRegistrationStore.Status in [.pending, .retired] {
            let probe = WrapperProbe(saved: snapshot(status)), store = makeStore(probe)
            store.restoreOnce()
            try await settle { !store.busy }
            XCTAssertFalse(store.canReconnectSavedAccount)
            store.reconnectSavedAccount()
            let counts = await probe.counts
            XCTAssertEqual(counts, [1, 0, 0, 0])
        }
        let saved = snapshot(.active)
        let failed = WrapperAccount(existing: true, failurePhase: .accountCheck,
            failure: NativeCodexTransportError.invalidRequest)
        let probe = WrapperProbe(saved: saved, accounts: [failed]), store = makeStore(probe)
        store.restoreOnce()
        try await settle { !store.busy && store.canReconnectSavedAccount }
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        XCTAssertFalse(store.canReconnectSavedAccount)
        store.reconnectSavedAccount()
        let counts = await probe.counts
        XCTAssertEqual(counts, [1, 0, 1, 0])
        quit.cancel()
        XCTAssertTrue(store.canReconnectSavedAccount)
        await store.cancelSignIn()
    }

    func testQuitRefusalNamesChatGPTAndItsNestedAccountHold() async throws {
        let account = WrapperAccount(existing: true)
        let store = makeStore(WrapperProbe(saved: snapshot(.active), accounts: [account]))
        store.restoreOnce()
        try await settle { !store.busy && store.subscription?.isConnected == true }
        let delegate = NativeApplicationDelegate()
        delegate.bindChatGPTConnections(store)
        let nested = try XCTUnwrap(store.subscription?.prepareForNativeQuit())
        XCTAssertTrue(nested.freeze())
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { _ in XCTFail("Refusal must be synchronous") }, .terminateCancel)
        XCTAssertEqual(delegate.quitCoordinator.errorMessage,
            "The ChatGPT account connection is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again.")
        nested.cancel()
        let outer = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(outer.freeze())
        XCTAssertEqual(delegate.quitCoordinator.requestTermination { _ in XCTFail("Refusal must be synchronous") }, .terminateCancel)
        XCTAssertEqual(delegate.quitCoordinator.errorMessage,
            "The ChatGPT connection is already preparing to close. Wait for that Quit attempt to finish or cancel it, then try again.")
        outer.cancel()
        await store.cancelSignIn()
    }

    func testRestoreReportsClosedRegistrationAndFactoryFailuresWithoutNewConsent() async throws {
        for factoryFailure in [false, true] {
            let saved = snapshot(.active)
            let failure = NativeChatGPTCredentialRecordError.storageUnavailable
            let probe = WrapperProbe(saved: saved,
                snapshotFailure: factoryFailure ? nil : failure,
                accountFailure: factoryFailure ? failure : nil)
            let store = makeStore(probe)
            store.restoreOnce()
            try await settle {
                !store.busy && (factoryFailure ? store.subscription?.connectionDiagnostic != nil : store.connectionDiagnostic != nil)
            }
            XCTAssertEqual(store.connectionDiagnostic, .init(phase: factoryFailure ? .accountSetup : .registration,
                                                            category: .protectedStorage))
            XCTAssertTrue(store.status?.contains(try XCTUnwrap(store.connectionDiagnostic).message) == true)
            XCTAssertEqual(store.registrationID, factoryFailure ? saved.entry.id : nil)
            let counts = await probe.counts
            XCTAssertEqual(counts, factoryFailure ? [1, 0, 1, 0] : [1, 0, 0, 0])
            store.restoreOnce()
            await Task.yield()
            let after = await probe.counts
            XCTAssertEqual(after, counts, "Reading or restoring status must not retry or create consent")
            await store.cancelSignIn()
        }
    }

    func testRestoredAccountFailurePhasesDoNotExposePayloadOrChangeRoute() async throws {
        let cases: [(WrapperAccount.FailurePhase, Error, NativeChatGPTConnectionDiagnostic.Category)] = [
            (.preparation, NativeChatGPTSessionError.unsupportedRefreshTiming, .refreshTiming),
            (.accountCheck, NSError(domain: "PRIVATE-DOMAIN", code: 401,
                userInfo: [NSLocalizedDescriptionKey: "PRIVATE-TOKEN https://invalid.example/?code=secret"]), .unknown),
            (.catalog, NativeChatGPTAccountUnavailableError(diagnosticCategory: .uncertainRefresh), .uncertainRefresh)
        ]
        for (phase, error, category) in cases {
            let saved = snapshot(.active), account = WrapperAccount(existing: true, failurePhase: phase, failure: error)
            let probe = WrapperProbe(saved: saved, accounts: [account]), store = makeStore(probe)
            store.restoreOnce()
            try await settle {
                if let state = store.subscription?.state, case .failed = state { return !store.busy }
                return false
            }
            let expectedPhase: NativeChatGPTConnectionDiagnostic.Phase = switch phase {
            case .preparation: .preparation
            case .accountCheck: .accountCheck
            case .catalog: .catalog
            }
            XCTAssertEqual(store.connectionDiagnostic, .init(phase: expectedPhase, category: category))
            let status = try XCTUnwrap(store.status)
            XCTAssertTrue(status.contains("Saved account state is retained; no other connection will be used."))
            XCTAssertFalse(status.contains("PRIVATE")); XCTAssertFalse(status.contains("https://"))
            XCTAssertEqual(store.registrationID, saved.entry.id)
            XCTAssertNil(store.catalogGeneration(for: saved.entry.id))
            XCTAssertNil(store.connection(for: UUID()))
            XCTAssertFalse(store.canSignIn); XCTAssertFalse(store.canRetrySignIn)
            let calls = await account.fixture.calls
            XCTAssertFalse(calls.contains("login"))
            let counts = await probe.counts
            XCTAssertEqual(counts, [1, 0, 1, 0], "Failure must not retry, fall back or create a registration")
            await store.cancelSignIn()
        }
    }

    func testCancelledPreparationCannotPublishDiagnosticOverSuccessor() async throws {
        let gate = WrapperGate(), saved = snapshot(.active)
        let original = WrapperAccount(existing: true, failurePhase: .preparation,
            failure: NativeChatGPTSessionError.tokenRejected, prepareGate: gate)
        let successor = WrapperAccount(existing: true)
        let probe = WrapperProbe(saved: saved, accounts: [original, successor]), store = makeStore(probe)
        store.restoreOnce(); try await entered(gate)
        let cancelled = Task { await store.cancelSignIn() }
        try await settle { gate.cancellationObserved }
        XCTAssertNil(store.connectionDiagnostic)
        await gate.release(); await cancelled.value
        try await settle { !store.busy }
        XCTAssertNil(store.connectionDiagnostic, "A cancelled old phase is not a connection failure")
        let subscription = try XCTUnwrap(store.subscription)
        subscription.reconnectSavedAccount() // Explicit fixture action, never automatic recovery.
        try await settle { subscription.isConnected && !store.busy }
        XCTAssertNil(store.connectionDiagnostic)
        XCTAssertEqual(store.status, "Connected to ChatGPT. Account plan is not reported.")
        XCTAssertEqual(store.registrationID, saved.entry.id)
        let counts = await probe.counts
        XCTAssertEqual(counts, [1, 0, 2, 0])
        await store.cancelSignIn()
    }

    func testConstructionIsInertAndAbsentRestoreRunsOnceWithoutOAuth() async throws {
        let probe = WrapperProbe()
        let store = makeStore(probe)
        XCTAssertTrue(store.canSignIn)
        var counts = await probe.counts
        XCTAssertEqual(counts, [0, 0, 0, 0])
        store.restoreOnce()
        try await settle { !store.busy }
        store.restoreOnce()
        await Task.yield()
        counts = await probe.counts
        XCTAssertEqual(counts, [1, 0, 0, 0])
        XCTAssertNil(store.registrationID)
        XCTAssertNil(store.subscription)
    }

    func testActiveRestoreCapturesExactRegistrationAndNeverOpensBrowser() async throws {
        let saved = snapshot(.active), account = WrapperAccount(existing: true)
        let probe = WrapperProbe(saved: saved, accounts: [account])
        let store = makeStore(probe)
        store.restoreOnce()
        try await settle { store.subscription?.isConnected == true && !store.busy }
        XCTAssertTrue(store.isRegistered(saved.entry.id))
        XCTAssertNotNil(store.connection(for: saved.entry.id))
        XCTAssertNil(store.connection(for: UUID()))
        let calls = await probe.accountCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.hostID, saved.hostID)
        XCTAssertEqual(calls.first?.id, saved.entry.id)
        XCTAssertNil(calls.first?.permit)
        let accountCalls = await account.fixture.calls
        XCTAssertFalse(accountCalls.contains("login"))
        store.restoreOnce()
        await Task.yield()
        let counts = await probe.counts
        XCTAssertEqual(counts[0], 1)
        await store.cancelSignIn()
    }

    func testPendingAndRetiredSnapshotsNeverAutomaticallyConnectOrRetarget() async throws {
        for status: NativeChatGPTRegistrationStore.Status in [.pending, .retired] {
            let saved = snapshot(status), probe = WrapperProbe(saved: saved)
            let store = makeStore(probe)
            store.restoreOnce()
            try await settle { !store.busy }
            let counts = await probe.counts
            XCTAssertEqual(counts, [1, 0, 0, 0])
            XCTAssertNil(store.subscription)
            XCTAssertEqual(store.registrationID, status == .pending ? saved.entry.id : nil)
            XCTAssertEqual(store.canSignIn, status == .retired)
            XCTAssertFalse(store.canRetrySignIn)
        }
    }

    func testExplicitSignInPassesOriginalPermitAndSignOutDrainsBeforeBackend() async throws {
        let created = try await creation(), account = WrapperAccount(existing: false)
        let probe = WrapperProbe(creations: [created], accounts: [account])
        var opened: [URL] = []
        let store = NativeChatGPTConnectionStore(backend: backend(probe), openBrowser: { opened.append($0); return true })
        store.signIn()
        try await settle { store.subscription?.state == .awaitingBrowser }
        XCTAssertEqual(opened.map(\.host), ["auth.openai.com"])
        let requests = await probe.accountCalls
        XCTAssertEqual(requests.first?.id, created.creation.id)
        XCTAssertEqual(requests.first?.hostID, created.creation.hostID)
        XCTAssertTrue(requests.first?.permit === created.permit)
        await account.fixture.complete(id: FakeAccountClient.loginID, success: true)
        try await settle { store.subscription?.isConnected == true && !store.busy }
        await store.signOut()
        XCTAssertNil(store.registrationID)
        XCTAssertNil(store.subscription)
        XCTAssertTrue(store.canSignIn)
        let signOuts = await probe.signOutCalls
        XCTAssertEqual(signOuts.count, 1)
        XCTAssertEqual(signOuts.first?.id, created.creation.id)
        XCTAssertEqual(signOuts.first?.hostID, created.creation.hostID)
        XCTAssertTrue(signOuts.first?.accountWasDrained == true)
    }

    func testLateCancelledCreationRetainsReferenceWithoutStartingOAuth() async throws {
        let created = try await creation(), gate = WrapperGate()
        let probe = WrapperProbe(creations: [created], createGate: gate)
        let store = makeStore(probe)
        store.signIn()
        try await entered(gate)
        let cancellation = Task { await store.cancelSignIn() }
        try await settle { gate.cancellationObserved }
        await gate.release()
        await cancellation.value
        try await settle { !store.busy }
        XCTAssertEqual(store.registrationID, created.creation.id)
        XCTAssertNil(store.subscription)
        XCTAssertFalse(store.canSignIn)
        let counts = await probe.counts
        XCTAssertEqual(counts, [0, 1, 0, 0])
    }

    func testLateCancelledSuccessfulSignOutClearsOnlyItsExactReferenceAndDoesNotDrainSuccessor() async throws {
        let prior = snapshot(.pending), next = try await creation(), gate = WrapperGate()
        let successor = WrapperAccount(existing: true)
        let probe = WrapperProbe(saved: prior, creations: [next], accounts: [successor], signOutGate: gate)
        let store = makeStore(probe)
        store.restoreOnce(); try await settle { !store.busy }
        let signOut = Task { await store.signOut() }
        try await entered(gate)
        let oldCancellation = Task { await store.cancelSignIn() }
        try await settle { gate.cancellationObserved }
        await gate.release()
        await signOut.value
        try await settle { store.canSignIn }
        store.signIn()
        await oldCancellation.value
        try await settle { store.subscription?.isConnected == true && !store.busy }
        XCTAssertEqual(store.registrationID, next.creation.id)
        let successorCalls = await successor.fixture.calls
        XCTAssertFalse(successorCalls.contains("disconnect"))
        await store.cancelSignIn()
    }

    func testBackendCleanupUncertaintyLatchesAndPreventsSignInAndSuccessfulQuit() async throws {
        for namespaceFailure in [false, true] {
            let probe = WrapperProbe(createCleanupFailure: !namespaceFailure, snapshotCleanupFailure: namespaceFailure)
            let store = makeStore(probe)
            if namespaceFailure { store.restoreOnce() } else { store.signIn() }
            try await settle { !store.busy }
            XCTAssertFalse(store.canSignIn)
            XCTAssertTrue(store.status?.contains("cleanup is incomplete") == true)
            XCTAssertFalse(store.canReconnectSavedAccount)
            XCTAssertEqual(store.connectionDiagnostic,
                           .init(phase: namespaceFailure ? .registration : .createRegistration,
                                 category: .cleanupIncomplete))
            let counts = await probe.counts
            store.signIn()
            store.reconnectSavedAccount()
            await Task.yield()
            let after = await probe.counts
            XCTAssertEqual(after, counts)
            let quit = try XCTUnwrap(store.prepareForNativeQuit())
            XCTAssertTrue(quit.freeze())
            let drained = await quit.drain()
            XCTAssertFalse(drained)
            quit.cancel()
            XCTAssertFalse(store.canSignIn)
        }
    }

    func testBackendSignOutCleanupFailureRetainsRegistrationAndClosesRouting() async throws {
        let saved = snapshot(.active), account = WrapperAccount(existing: true)
        let probe = WrapperProbe(saved: saved, accounts: [account], signOutCleanupFailure: true)
        let store = makeStore(probe)
        store.restoreOnce()
        try await settle { store.subscription?.isConnected == true && !store.busy }
        await store.signOut()
        XCTAssertEqual(store.registrationID, saved.entry.id)
        XCTAssertNil(store.connection(for: saved.entry.id))
        XCTAssertFalse(store.canSignIn)
        XCTAssertFalse(store.canReconnectSavedAccount)
        XCTAssertEqual(store.connectionDiagnostic, .init(phase: .signOut, category: .cleanupIncomplete))
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        let drained = await quit.drain()
        XCTAssertFalse(drained)
        quit.cancel()
    }

    func testQuitSnapshotStalesWhenRestoreInstallsDifferentWorkAndStoreIdentity() async throws {
        let saved = snapshot(.active), gate = WrapperGate(), account = WrapperAccount(existing: true)
        let probe = WrapperProbe(saved: saved, accounts: [account], snapshotGate: gate)
        let store = makeStore(probe)
        store.restoreOnce(); try await entered(gate)
        let stale = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(stale.isCurrent())
        await gate.release()
        try await settle { store.subscription?.isConnected == true && !store.busy }
        XCTAssertFalse(stale.isCurrent())
        XCTAssertFalse(stale.freeze())
        let current = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(current.freeze())
        XCTAssertNil(store.connection(for: saved.entry.id))
        let drained = await current.drain()
        XCTAssertTrue(drained)
        let counts = await probe.counts
        XCTAssertEqual(counts[3], 0, "Quit is runtime retirement, never OAuth sign-out")
        XCTAssertEqual(store.registrationID, saved.entry.id)
        current.cancel()
    }

    func testQuitJoinsLateCreationAndNeverStartsItsBrowserOrAccountFactory() async throws {
        let created = try await creation(), gate = WrapperGate()
        let probe = WrapperProbe(creations: [created], createGate: gate)
        let store = makeStore(probe)
        store.signIn(); try await entered(gate)
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        let draining = Task { await quit.drain() }
        try await settle { gate.cancellationObserved }
        await gate.release()
        let drained = await draining.value
        XCTAssertTrue(drained)
        XCTAssertEqual(store.registrationID, created.creation.id)
        XCTAssertNil(store.subscription)
        let counts = await probe.counts
        XCTAssertEqual(counts, [0, 1, 0, 0])
        XCTAssertFalse(store.canSignIn)
        quit.cancel()
    }

    private func backend(_ probe: WrapperProbe) -> NativeChatGPTConnectionStore.Backend {
        .init(snapshot: { try await probe.snapshot() }, create: { try await probe.create() },
            account: { try await probe.account(hostID: $0, id: $1, permit: $2) },
            signOut: { try await probe.signOut(hostID: $0, id: $1) })
    }
    private func makeStore(_ probe: WrapperProbe) -> NativeChatGPTConnectionStore {
        NativeChatGPTConnectionStore(backend: backend(probe), openBrowser: { _ in XCTFail("Unexpected browser opening"); return false })
    }
    private func snapshot(_ status: NativeChatGPTRegistrationStore.Status) -> NativeChatGPTRegistrationStore.Snapshot {
        .init(hostID: "urn:uuid:" + UUID().uuidString.lowercased(), entry: .init(id: UUID(), status: status))
    }
    private func creation() async throws -> NativeChatGPTConnectionServices.CreatedRegistration {
        let root = try disposablePath("fusion-siwc-wrapper")
        let services = NativeChatGPTConnectionServices(rootURL: root, transport: WrapperUnusedTransport(),
            vault: NativeChatGPTCredentialVault(backend: WrapperUnusedVault()))
        return try await services.createRegistration()
    }
    private func settle(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Wrapper did not settle"); throw NativeChatGPTConnectionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    private func entered(_ gate: WrapperGate) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await gate.entered) {
            guard ContinuousClock.now < deadline else { XCTFail("Fixture gate was not reached"); throw NativeChatGPTConnectionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private actor WrapperGate {
    private(set) var entered = false
    private var released = false
    private let cancellation = WrapperCancellationFlag()
    nonisolated var cancellationObserved: Bool { cancellation.value }
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        entered = true
        let cancellation = cancellation
        await withTaskCancellationHandler {
            if !released { await withCheckedContinuation { waiters.append($0) } }
        } onCancel: { cancellation.mark() }
    }
    func release() { released = true; let owned = waiters; waiters.removeAll(); owned.forEach { $0.resume() } }
}

private actor WrapperProbe {
    struct AccountCall: Sendable { let hostID: String; let id: UUID; let permit: NativeChatGPTNewRegistrationPermit? }
    struct SignOutCall: Sendable { let hostID: String; let id: UUID; let accountWasDrained: Bool }
    private let saved: NativeChatGPTRegistrationStore.Snapshot?
    private var creations: [NativeChatGPTConnectionServices.CreatedRegistration]
    private let accounts: [WrapperAccount]
    private let snapshotGate: WrapperGate?, createGate: WrapperGate?, signOutGate: WrapperGate?
    private let createCleanupFailure: Bool, snapshotCleanupFailure: Bool, signOutCleanupFailure: Bool
    private let snapshotFailure: Error?, accountFailure: Error?
    private(set) var counts = [0, 0, 0, 0]
    private(set) var accountCalls: [AccountCall] = []
    private(set) var signOutCalls: [SignOutCall] = []
    init(saved: NativeChatGPTRegistrationStore.Snapshot? = nil,
         creations: [NativeChatGPTConnectionServices.CreatedRegistration] = [], accounts: [WrapperAccount] = [],
         snapshotGate: WrapperGate? = nil, createGate: WrapperGate? = nil, signOutGate: WrapperGate? = nil,
         createCleanupFailure: Bool = false, snapshotCleanupFailure: Bool = false, signOutCleanupFailure: Bool = false,
         snapshotFailure: Error? = nil, accountFailure: Error? = nil) {
        self.saved = saved; self.creations = creations; self.accounts = accounts
        self.snapshotGate = snapshotGate; self.createGate = createGate; self.signOutGate = signOutGate
        self.createCleanupFailure = createCleanupFailure; self.snapshotCleanupFailure = snapshotCleanupFailure
        self.signOutCleanupFailure = signOutCleanupFailure
        self.snapshotFailure = snapshotFailure; self.accountFailure = accountFailure
    }
    func snapshot() async throws -> NativeChatGPTRegistrationStore.Snapshot? {
        counts[0] += 1; await snapshotGate?.hold()
        if snapshotCleanupFailure { throw NativeChatGPTNamespaceError.cleanupIncomplete }
        if let snapshotFailure { throw snapshotFailure }
        return saved
    }
    func create() async throws -> NativeChatGPTConnectionServices.CreatedRegistration {
        counts[1] += 1; await createGate?.hold()
        if createCleanupFailure { throw NativeChatGPTConnectionError.cleanupIncomplete }
        guard !creations.isEmpty else { throw NativeChatGPTConnectionError.unavailable }
        return creations.removeFirst()
    }
    func account(hostID: String, id: UUID, permit: NativeChatGPTNewRegistrationPermit?) throws -> any NativeCodexAccountConnecting {
        let index = counts[2]; counts[2] += 1
        accountCalls.append(.init(hostID: hostID, id: id, permit: permit))
        if let accountFailure { throw accountFailure }
        guard accounts.indices.contains(index) else { throw NativeChatGPTConnectionError.unavailable }
        return accounts[index]
    }
    func signOut(hostID: String, id: UUID) async throws {
        counts[3] += 1
        let wasDrained: Bool
        if let account = accounts.first {
            let calls = await account.fixture.calls
            wasDrained = calls.contains("disconnect")
        } else { wasDrained = true }
        signOutCalls.append(.init(hostID: hostID, id: id, accountWasDrained: wasDrained))
        await signOutGate?.hold()
        if signOutCleanupFailure { throw NativeChatGPTConnectionError.cleanupIncomplete }
    }
}

/// Explicit async protocol witnesses avoid selecting inherited compatibility defaults.
private actor WrapperAccount: NativeCodexAccountConnecting {
    enum FailurePhase { case preparation, accountCheck, catalog }
    let fixture: FakeAccountClient
    private let failurePhase: FailurePhase?
    private let failure: Error?
    private let prepareGate: WrapperGate?
    init(existing: Bool, failurePhase: FailurePhase? = nil, failure: Error? = nil, prepareGate: WrapperGate? = nil) {
        fixture = FakeAccountClient(existing: existing, plan: nil)
        self.failurePhase = failurePhase; self.failure = failure; self.prepareGate = prepareGate
    }
    func prepare() async throws {
        await fixture.prepare(); await prepareGate?.hold()
        if failurePhase == .preparation, let failure { throw failure }
    }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { await fixture.events() }
    func readAccount() async throws -> NativeCodexAccountSummary? {
        if failurePhase == .accountCheck, let failure { throw failure }
        return await fixture.readAccount()
    }
    func login() async throws -> NativeCodexLoginChallenge { try await fixture.login() }
    func cancelLogin(id: String) async { await fixture.cancelLogin(id: id) }
    func models() async throws -> [NativeCodexModel] {
        if failurePhase == .catalog, let failure { throw failure }
        return try await fixture.models()
    }
    func disconnect() async -> Bool { await disconnectState() == .settled }
    var cleanupState: NativeRuntimeCleanupState { get async { await fixture.cleanupState } }
    func disconnectState() async -> NativeRuntimeCleanupState {
        _ = await fixture.disconnect()
        return await fixture.cleanupState
    }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState {
        _ = await fixture.disconnect()
        return await fixture.cleanupState
    }
}

private struct WrapperUnusedTransport: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        XCTFail("Wrapper fixture must not use real or synthetic HTTP")
        throw NativeChatGPTConnectionError.unavailable
    }
}
private struct WrapperUnusedVault: NativeKeychainBackend {
    func read(account: String) throws -> Data? { XCTFail("Permit creation must not read credentials"); return nil }
    func write(_ data: Data, account: String) throws { XCTFail("Permit creation must not write credentials") }
    func remove(account: String) throws { XCTFail("Permit creation must not remove credentials") }
}

private final class WrapperCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var value: Bool { lock.withLock { cancelled } }
    func mark() { lock.withLock { cancelled = true } }
}
