import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTConnectionServicesTests: XCTestCase {
    func testTimedOutOwnerOffersBoundOneUseSuccessorAfterDrainWithoutRearmingOldPermit() async throws {
        let fixture = try ConnectionServicesFixture(), created = try await fixture.services.createRegistration()
        let account = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, allowNew: created.permit)
        try await account.prepare()
        let first = try await account.login()
        await account.markLoginTimedOut(id: first.id)
        XCTAssertFalse(created.permit.hasRetry)
        XCTAssertThrowsError(try fixture.services.retryAuthorizationPermit(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, after: created.permit))
        await account.cancelLogin(id: first.id)
        XCTAssertFalse(created.permit.hasRetry, "Callback cancellation alone does not retire its namespace owner")
        let settled = await account.disconnectState()
        XCTAssertEqual(settled, .settled); XCTAssertTrue(created.permit.hasRetry)

        let foreignService = NativeChatGPTConnectionServices(rootURL: fixture.root, transport: fixture.source.transport,
            vault: fixture.vault)
        XCTAssertThrowsError(try foreignService.retryAuthorizationPermit(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, after: created.permit))
        XCTAssertThrowsError(try fixture.services.retryAuthorizationPermit(expectedHostID: "urn:uuid:" + UUID().uuidString,
            registrationID: created.creation.id, after: created.permit))
        XCTAssertThrowsError(try fixture.services.retryAuthorizationPermit(expectedHostID: created.creation.hostID,
            registrationID: UUID(), after: created.permit))
        let successor = try fixture.services.retryAuthorizationPermit(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, after: created.permit)
        XCTAssertFalse(created.permit.hasRetry)
        XCTAssertThrowsError(try fixture.services.retryAuthorizationPermit(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, after: created.permit))

        let stale = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, allowNew: created.permit)
        do { try await stale.prepare(); XCTFail("Original factory regained authorization") } catch {}
        let staleDrain = await stale.disconnectState()
        XCTAssertEqual(staleDrain, .settled)
        let retry = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, allowNew: successor)
        try await retry.prepare()
        let second = try await retry.login()
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertNotEqual(first.url, second.url)
        await retry.cancelLogin(id: second.id)
        let retryDrain = await retry.disconnectState()
        XCTAssertEqual(retryDrain, .settled); XCTAssertFalse(successor.hasRetry)
        let snapshot = try await fixture.services.snapshot(), requests = await fixture.source.transport.requests
        XCTAssertEqual(snapshot?.entry.id, created.creation.id)
        XCTAssertEqual(snapshot?.entry.status, .pending)
        XCTAssertNil(try fixture.vault.load(registrationID: created.creation.id, expectedHostID: created.creation.hostID))
        XCTAssertTrue(requests.isEmpty)
    }

    func testCancelledOrUnmarkedAttemptCannotOfferSuccessor() async throws {
        for mode in 0..<3 {
            let fixture = try ConnectionServicesFixture(), created = try await fixture.services.createRegistration()
            let account = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
                registrationID: created.creation.id, allowNew: created.permit)
            try await account.prepare()
            let challenge = try await account.login()
            if mode == 0 { await account.markLoginTimedOut(id: UUID().uuidString) }
            if mode == 1 {
                await account.markLoginTimedOut(id: challenge.id)
                created.permit.invalidateRetry()
            }
            await account.cancelLogin(id: challenge.id)
            let settled = await account.disconnectState()
            XCTAssertEqual(settled, .settled)
            await account.markLoginTimedOut(id: challenge.id)
            XCTAssertFalse(created.permit.hasRetry)
            XCTAssertThrowsError(try fixture.services.retryAuthorizationPermit(expectedHostID: created.creation.hostID,
                registrationID: created.creation.id, after: created.permit))
        }
    }

    func testSuccessorRefusesReplacedNamespaceBeforeProtectedRead() async throws {
        let fixture = try ConnectionServicesFixture(), created = try await fixture.services.createRegistration()
        let account = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, allowNew: created.permit)
        try await account.prepare()
        let challenge = try await account.login()
        await account.markLoginTimedOut(id: challenge.id)
        await account.cancelLogin(id: challenge.id)
        let settled = await account.disconnectState()
        XCTAssertEqual(settled, .settled)
        let successor = try fixture.services.retryAuthorizationPermit(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, after: created.permit)
        let original = fixture.root.appendingPathExtension("original")
        try FileManager.default.moveItem(at: fixture.root, to: original)
        try FileManager.default.copyItem(at: original, to: fixture.root)
        let reads = fixture.backend.readCount
        do {
            _ = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
                registrationID: created.creation.id, allowNew: successor)
            XCTFail("Retry crossed namespace replacement")
        } catch { XCTAssertEqual(error as? NativeChatGPTNamespaceError, .changed) }
        XCTAssertEqual(fixture.backend.readCount, reads)
        XCTAssertFalse(successor.hasRetry)
    }

    @MainActor func testWrapperPresentsExplicitRetryAndReusesRegistrationWithFreshAuthorization() async throws {
        let fixture = try ConnectionServicesFixture()
        var opened: [URL] = []
        let store = NativeChatGPTConnectionStore(backend: .init(fixture.services),
            openBrowser: { opened.append($0); return true }, loginTimeout: .milliseconds(40))
        store.signIn()
        try await waitForWrapper { store.canRetrySignIn }
        let registration = try XCTUnwrap(store.registrationID), originalStore = try XCTUnwrap(store.subscription)
        XCTAssertTrue(store.status?.contains("Retry") == true)
        XCTAssertFalse(store.canSignIn)
        XCTAssertEqual(opened.count, 1)
        store.retrySignIn(); store.retrySignIn()
        try await waitForWrapper { opened.count == 2 }
        XCTAssertEqual(store.registrationID, registration)
        XCTAssertFalse(store.subscription === originalStore)
        for name in ["state", "code_challenge", "nonce"] {
            let first = URLComponents(url: opened[0], resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
            let second = URLComponents(url: opened[1], resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
            XCTAssertNotNil(first); XCTAssertNotNil(second); XCTAssertNotEqual(first, second)
        }
        await store.cancelSignIn()
        XCTAssertFalse(store.canRetrySignIn)
        store.retrySignIn()
        XCTAssertEqual(opened.count, 2)
        let snapshot = try await fixture.services.snapshot(), requests = await fixture.source.transport.requests
        XCTAssertEqual(snapshot?.entry.id, registration); XCTAssertEqual(snapshot?.entry.status, .pending)
        XCTAssertTrue(requests.isEmpty)

        let restored = NativeChatGPTConnectionStore(backend: .init(fixture.services),
            openBrowser: { _ in XCTFail("Retained pending state opened OAuth"); return false })
        restored.restoreOnce()
        try await waitForWrapper { !restored.busy }
        XCTAssertEqual(restored.registrationID, registration)
        XCTAssertFalse(restored.canRetrySignIn)
    }

    @MainActor func testQuitInvalidatesTimeoutRetryEvenWhenQuitIsCancelled() async throws {
        let fixture = try ConnectionServicesFixture()
        var opens = 0
        let store = NativeChatGPTConnectionStore(backend: .init(fixture.services),
            openBrowser: { _ in opens += 1; return true }, loginTimeout: .milliseconds(20))
        store.signIn()
        try await waitForWrapper { store.canRetrySignIn }
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        let drained = await quit.drain()
        XCTAssertTrue(drained)
        quit.cancel()
        XCTAssertFalse(store.canRetrySignIn)
        store.retrySignIn()
        XCTAssertEqual(opens, 1)
    }

    @MainActor private func waitForWrapper(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Retry fixture did not settle"); throw NativeChatGPTConnectionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func testConstructionAndAbsentSnapshotDoNotCreateNamespaceOrReadVault() async throws {
        let fixture = try ConnectionServicesFixture()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.path))
        let snapshot = try await fixture.services.snapshot()
        XCTAssertNil(snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.path))
        XCTAssertEqual(fixture.backend.readCount, 0)
        let requests = await fixture.source.transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testExplicitCreationProvidesOnePermitAndOwnerMustRetireBeforeReconnect() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        let snapshot = try await fixture.services.snapshot()
        XCTAssertEqual(snapshot?.entry.id, created.creation.id)
        XCTAssertEqual(snapshot?.entry.status, .pending)
        let account = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, allowNew: created.permit)
        try await account.prepare()
        let unsignedAccount = try await account.readAccount()
        XCTAssertNil(unsignedAccount)
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: fixture.root)) {
            XCTAssertEqual($0 as? NativeChatGPTNamespaceError, .busy)
        }
        let retired = await account.disconnectState()
        XCTAssertEqual(retired, .settled)
        let restored = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, allowNew: created.permit)
        do { try await restored.prepare(); XCTFail("Consumed permit regained initial authorization") } catch {}
        let restoredRetirement = await restored.disconnectState()
        XCTAssertEqual(restoredRetirement, .settled)
        let requests = await fixture.source.transport.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertFalse(String(describing: created.permit).contains(created.creation.id.uuidString))
    }

    func testFailedFirstFactoryAttemptStillConsumesNewAuthorizationPermit() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        let held = try NativeChatGPTNamespaceLease(rootURL: fixture.root)
        do {
            _ = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
                registrationID: created.creation.id, allowNew: created.permit)
            XCTFail("Busy namespace acquired")
        } catch { XCTAssertEqual(error as? NativeChatGPTNamespaceError, .busy) }
        XCTAssertEqual(held.releaseAfterOwnedDrain(), .settled)
        let restored = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id, allowNew: created.permit)
        do { try await restored.prepare(); XCTFail("Automatic retry regained authorization") } catch {}
        let settled = await restored.disconnectState()
        XCTAssertEqual(settled, .settled)
    }

    func testWrongMetadataBindingRefusesBeforeVaultAndReleasesConstructorLease() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        for mismatchHost in [false, true] {
            do {
                _ = try await fixture.services.makeAccount(
                    expectedHostID: mismatchHost ? "urn:uuid:" + UUID().uuidString : created.creation.hostID,
                    registrationID: mismatchHost ? created.creation.id : UUID())
                XCTFail("Foreign registration routed")
            } catch { XCTAssertEqual(error as? NativeChatGPTConnectionError, .changedRegistration) }
            let next = try NativeChatGPTNamespaceLease(rootURL: fixture.root)
            XCTAssertEqual(next.releaseAfterOwnedDrain(), .settled)
        }
        XCTAssertEqual(fixture.backend.readCount, 0)
    }

    func testReadyRestorationUsesSameIdentityAndRuntimeStopNeverRevokes() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        try await fixture.seedReady(created.creation)
        let account = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id)
        try await account.prepare()
        let models = try await account.models()
        XCTAssertEqual(models.map(\.id), ["new-model"])
        let settled = await account.disconnectState()
        XCTAssertEqual(settled, .settled)
        let stored = try fixture.vault.load(registrationID: created.creation.id, expectedHostID: created.creation.hostID)
        XCTAssertEqual(try stored?.restoreReadyCredentials().identity.subject, "account-A")
        let snapshot = try await fixture.services.snapshot(), requests = await fixture.source.transport.requests
        XCTAssertEqual(snapshot?.entry.status, .active)
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-access")
    }

    func testDisconnectJoinsHeldCatalogBeforeNamespaceRelease() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        try await fixture.seedReady(created.creation)
        let account = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID,
            registrationID: created.creation.id)
        try await account.prepare()
        await fixture.source.transport.holdNext(path: "/v1/models")
        let catalog = Task { try await account.models() }
        await fixture.source.transport.waitUntilHeld()
        let retirement = Task { await account.disconnectState() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await account.cleanupState != .pending {
            guard ContinuousClock.now < deadline else { throw NativeChatGPTConnectionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertThrowsError(try NativeChatGPTNamespaceLease(rootURL: fixture.root)) {
            XCTAssertEqual($0 as? NativeChatGPTNamespaceError, .busy)
        }
        await fixture.source.transport.release()
        do { _ = try await catalog.value; XCTFail("Retired catalog published") } catch {}
        let settled = await retirement.value
        XCTAssertEqual(settled, .settled)
        let next = try NativeChatGPTNamespaceLease(rootURL: fixture.root)
        XCTAssertEqual(next.releaseAfterOwnedDrain(), .settled)
        let requests = await fixture.source.transport.requests
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
    }

    func testExplicitSignOutRevokesRemovesAndRetiresOnlyMatchingRegistration() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        try await fixture.seedReady(created.creation)
        try await fixture.services.signOut(expectedHostID: created.creation.hostID, registrationID: created.creation.id)
        let snapshot = try await fixture.services.snapshot(), requests = await fixture.source.transport.requests
        XCTAssertEqual(snapshot?.entry.status, .retired)
        XCTAssertEqual(snapshot?.entry.id, created.creation.id)
        XCTAssertNil(try fixture.vault.load(registrationID: created.creation.id, expectedHostID: created.creation.hostID))
        XCTAssertEqual(requests.filter { $0.url?.path == "/revoke" }.count, 1)
        do {
            _ = try await fixture.services.makeAccount(expectedHostID: created.creation.hostID, registrationID: created.creation.id)
            XCTFail("Retired saved reference silently retargeted")
        } catch { XCTAssertEqual(error as? NativeChatGPTConnectionError, .changedRegistration) }
        let next = try await fixture.services.createRegistration()
        XCTAssertNotEqual(next.creation.id, created.creation.id)
        XCTAssertEqual(next.creation.hostID, created.creation.hostID)
    }

    func testMissingProtectedRecordNeverClaimsSignOutOrRetiresActiveOrPendingMetadata() async throws {
        for active in [false, true] {
            let fixture = try ConnectionServicesFixture()
            let created = try await fixture.services.createRegistration()
            if active {
                try await fixture.seedReady(created.creation)
                try fixture.vault.remove(registrationID: created.creation.id, expectedHostID: created.creation.hostID)
            }
            let before = try await fixture.services.snapshot()
            let requestCount = await fixture.source.transport.requests.count
            do {
                try await fixture.services.signOut(expectedHostID: created.creation.hostID, registrationID: created.creation.id)
                XCTFail("Missing credentials claimed revoked or abandoned")
            } catch { XCTAssertEqual(error as? NativeChatGPTConnectionError, .unavailable) }
            let after = try await fixture.services.snapshot()
            let requests = await fixture.source.transport.requests
            XCTAssertEqual(after, before)
            XCTAssertEqual(after?.entry.status, active ? .active : .pending)
            XCTAssertEqual(requests.count, requestCount)
            XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
            XCTAssertNil(try fixture.vault.load(registrationID: created.creation.id, expectedHostID: created.creation.hostID))
            let released = try NativeChatGPTNamespaceLease(rootURL: fixture.root)
            XCTAssertEqual(released.releaseAfterOwnedDrain(), .settled)
        }
    }

    func testUnknownInitialExchangeIsPreservedAndNeverClaimedRevoked() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        try fixture.vault.save(NativeChatGPTCredentialRecord(authorizationPending: created.creation.id,
            hostID: created.creation.hostID))
        do {
            try await fixture.services.signOut(expectedHostID: created.creation.hostID, registrationID: created.creation.id)
            XCTFail("Unknown initial exchange claimed revoked")
        } catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .cleanupIncomplete) }
        let snapshot = try await fixture.services.snapshot(), requests = await fixture.source.transport.requests
        XCTAssertEqual(snapshot?.entry.status, .pending)
        XCTAssertEqual(try fixture.vault.load(registrationID: created.creation.id,
            expectedHostID: created.creation.hostID)?.phase, .authorizationPending)
        XCTAssertTrue(requests.isEmpty)
    }

    func testFailedRevocationPreservesRecordAndActiveMetadataForExplicitRecovery() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        try await fixture.seedReady(created.creation)
        await fixture.source.transport.failRevocation()
        do {
            try await fixture.services.signOut(expectedHostID: created.creation.hostID, registrationID: created.creation.id)
            XCTFail("Failed revocation claimed signed out")
        } catch {}
        let snapshot = try await fixture.services.snapshot()
        XCTAssertEqual(snapshot?.entry.status, .active)
        XCTAssertEqual(try fixture.vault.load(registrationID: created.creation.id,
            expectedHostID: created.creation.hostID)?.phase, .revocationPending)
    }

    func testFailedProtectedRemovalDoesNotRetireMetadata() async throws {
        let fixture = try ConnectionServicesFixture()
        let created = try await fixture.services.createRegistration()
        try await fixture.seedReady(created.creation)
        fixture.backend.failRemoval = true
        do {
            try await fixture.services.signOut(expectedHostID: created.creation.hostID, registrationID: created.creation.id)
            XCTFail("Failed protected removal retired registration")
        } catch {}
        let snapshot = try await fixture.services.snapshot()
        XCTAssertEqual(snapshot?.entry.status, .active)
        XCTAssertEqual(try fixture.vault.load(registrationID: created.creation.id,
            expectedHostID: created.creation.hostID)?.phase, .revocationPending)
    }
}

private struct ConnectionServicesFixture {
    let disposable: DisposableTestRoot
    let root: URL
    let source: NativeChatGPTSessionFixture
    let backend = ConnectionServicesMemoryBackend()
    let vault: NativeChatGPTCredentialVault
    let services: NativeChatGPTConnectionServices
    init() throws {
        disposable = try DisposableTestRoot()
        root = disposable.url.appendingPathComponent("fusion-siwc-services-" + UUID().uuidString)
        source = try NativeChatGPTSessionFixture()
        let clock = source.clock
        vault = NativeChatGPTCredentialVault(backend: backend, now: { clock.now() })
        services = NativeChatGPTConnectionServices(rootURL: root, transport: source.transport,
            vault: vault, now: { clock.now() })
    }
    func seedReady(_ creation: NativeChatGPTRegistrationStore.Creation) async throws {
        let credentials = try await source.client.exchange(source.code())
        let lease = try NativeChatGPTNamespaceLease(rootURL: root)
        do {
            try vault.save(NativeChatGPTCredentialRecord(registrationID: creation.id, hostID: creation.hostID,
                credentials: credentials))
            _ = try await NativeChatGPTRegistrationStore(lease: lease).markActive(id: creation.id)
            XCTAssertEqual(lease.releaseAfterOwnedDrain(), .settled)
        } catch { _ = lease.releaseAfterOwnedDrain(); throw error }
    }
}

private final class ConnectionServicesMemoryBackend: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var reads = 0, failRemove = false
    var readCount: Int { lock.withLock { reads } }
    var failRemoval: Bool { get { lock.withLock { failRemove } } set { lock.withLock { failRemove = newValue } } }
    func read(account: String) throws -> Data? { lock.withLock { reads += 1; return values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func remove(account: String) throws {
        try lock.withLock {
            guard !failRemove else { throw NativeChatGPTCredentialRecordError.storageUnavailable }
            values.removeValue(forKey: account)
        }
    }
}
