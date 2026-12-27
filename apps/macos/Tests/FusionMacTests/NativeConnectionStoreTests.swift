import CryptoKit
import AppKit
import ApplicationServices
import SwiftUI
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeConnectionStoreTests: XCTestCase {
    func testReturningAccountRequestsBothEnabledScopesAndAcceptsDecliningChatSync() async throws {
        let fixture = try ConnectionFixture()
        await fixture.client.advertiseDeviceLink()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()

        let replacement = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B", scope: .deviceLink)
        await fixture.client.setGrant(replacement)
        fixture.store.rememberedConsent = { account in
            XCTAssertEqual(account, fixture.grant.session.key)
            return [.deviceLink, .chatSync, .vaultSync]
        }
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let attempts = await fixture.client.starts
        XCTAssertEqual(attempts.map(\.consentScopes), [[], [.deviceLink, .chatSync]])
        XCTAssertEqual(fixture.store.connected?.credentialKey, replacement.session.credentialKey)
        XCTAssertEqual(fixture.store.connected?.consentScopes, [.deviceLink])
    }

    func testRejectsDifferentBrowserOwnerThenAllowsExplicitAccountSwitchWithoutScopes() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        fixture.store.rememberedConsent = { _ in [.chatSync] }
        let other = try makeGrant(issuer: fixture.issuer, owner: "owner-b", tokenLetter: "B", scope: .chatSync)
        await fixture.client.setGrant(other)
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let revoked = await fixture.client.revoked
        XCTAssertEqual(revoked, [other.accessToken])
        XCTAssertEqual(fixture.store.connected?.credentialKey, fixture.grant.session.credentialKey)

        let otherWithoutConsent = try makeGrant(issuer: fixture.issuer, owner: "owner-b", tokenLetter: "C")
        await fixture.client.setGrant(otherWithoutConsent)
        fixture.store.connect(to: fixture.issuer.rawValue, choosingDifferentAccount: true)
        await fixture.store.waitForCurrentOperation()
        let scopes = await fixture.client.starts.last?.consentScopes
        XCTAssertEqual(scopes, [])
        XCTAssertEqual(fixture.store.connected?.credentialKey, otherWithoutConsent.session.credentialKey)
    }

    func testInstallationIdentifierIsLimitedToAdvertisingServersAndPrimarySignIn() async throws {
        let installation = UUID()
        let fixture = try ConnectionFixture(installationID: TestInstallationID(value: installation))
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        await fixture.client.advertiseInstallationID()
        let replacement = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B")
        await fixture.client.setGrant(replacement)
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()

        let hosted = try XCTUnwrap(fixture.store.hostedSession)
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        let sharing = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "C", scope: .share)
        await fixture.client.setGrant(sharing)
        fixture.store.authorizeSharing()
        await fixture.store.waitForCurrentOperation()
        let attempts = await fixture.client.starts
        XCTAssertEqual(attempts.map(\.installationID), [nil, installation, nil])
        XCTAssertEqual(attempts.last?.consentScopes, [.share])
        XCTAssertEqual(fixture.store.connected?.credentialKey, replacement.session.credentialKey)
    }

    func testInstallationIdentifierSurvivesSignOutAndStorageFailureSignsInWithoutIt() async throws {
        let mac = UUID()
        let backend = InstallationIDFixture()
        let provider = KeychainNativeInstallationIDStore(backend: backend, hardwareID: { mac })
        let fixture = try ConnectionFixture(installationID: provider)
        await fixture.client.advertiseInstallationID()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        fixture.store.signOut()
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        let before = await fixture.client.starts.first?.installationID
        let after = await KeychainNativeInstallationIDStore(backend: backend, hardwareID: { mac }).identifier()
        XCTAssertNotNil(before)
        XCTAssertEqual(before, after)
        XCTAssertEqual(backend.insertCount, 2)

        let broken = KeychainNativeInstallationIDStore(backend: InstallationIDFixture(failSave: true),
                                                       hardwareID: { mac })
        let fallback = try ConnectionFixture(installationID: broken)
        await fallback.client.advertiseInstallationID()
        fallback.store.connect(to: fallback.issuer.rawValue)
        await fallback.store.waitForCurrentOperation()
        let attempt = await fallback.client.starts.first
        XCTAssertNotNil(attempt)
        XCTAssertNil(attempt?.installationID)
        XCTAssertEqual(fallback.store.connected?.credentialKey, fallback.grant.session.credentialKey)
    }

    func testRejectedHostedRequestChecksSessionBeforeReportingSignedOut() async throws {
        let fixture = try ConnectionFixture(handshake: UnauthorizedHostedHandshake())
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let hosted = try XCTUnwrap(fixture.store.hostedSession)
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected?.credentialKey, fixture.grant.session.credentialKey)
        XCTAssertNil(fixture.store.serverEndedAccount)

        await fixture.client.endSession()
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertEqual(fixture.store.serverEndedAccount, fixture.grant.session.key)
        XCTAssertEqual(fixture.store.notice, "Signed out on this Mac. Sign in again")
        XCTAssertTrue(fixture.store.canChooseDifferentAccount(at: fixture.issuer.rawValue))
    }

    func testHostRefusesToEnableWhenStorageIsUnavailable() async throws {
        struct AdvertisedDeviceLinkHandshake: NativeHostedHandshaking {
            func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
                NativeHostedHandshake(serverVersion: "1.0.0", protocolVersion: 1,
                    minClientProtocol: 1, maxClientProtocol: 1, capabilities: [NativeSession.deviceLinkCapability])
            }
        }
        struct UnavailableStorage: NativeDeviceLinkSecretStorage {
            func load() throws -> Data? { throw NativeDeviceLinkStorageError.unavailable }
            func save(_ data: Data) throws { throw NativeDeviceLinkStorageError.unavailable }
            func delete() throws { throw NativeDeviceLinkStorageError.unavailable }
        }
        // Reuse this suite's entirely in-memory auth client, browser, vault and
        // metadata. No installed account or real Keychain is consulted.
        let fixture = try ConnectionFixture(handshake: AdvertisedDeviceLinkHandshake())
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let hosted = try XCTUnwrap(fixture.store.hostedSession)
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        XCTAssertTrue(hosted.advertisesDeviceLink)
        XCTAssertFalse(hosted.hasCurrentDeviceLinkConsent)

        let host = NativeDeviceLinkHost(storage: UnavailableStorage())
        defer { host.disconnectFixture() }
        host.bind(connection: fixture.store, profileID: LocalProfileID(UUID()),
                  projects: { [] }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        host.setEnabled(true)
        XCTAssertFalse(host.isEnabled)
        XCTAssertFalse(host.isEnabling)
        XCTAssertEqual(host.statusMessage, "Unlock secure storage to allow linked phones.")
        XCTAssertTrue(fixture.store.connected?.credentialKey == fixture.grant.session.credentialKey)
    }

    func testChatSyncSwitchNamesUnexpectedLocalItemWithoutChangingIt() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        let folder = fixture.root.appendingPathComponent("chats-v2")
        let unexpected = folder.appendingPathComponent(".DS_Store")
        let bytes = Data("Synthetic contents must not appear".utf8)
        try bytes.write(to: unexpected)
        try NativeChatSyncLegacyFixture.write(in: fixture.root, owner: fixture.library.ownerID)
        let scoped = try makeGrant(issuer: fixture.connection.issuer, owner: "owner-a", tokenLetter: "B", scope: .chatSync)
        await fixture.connection.client.setGrant(scoped)
        fixture.enable()
        await fixture.connection.store.waitForCurrentOperation()
        await eventually { !fixture.driver.isEnabling }
        XCTAssertEqual(fixture.driver.notice,
                       "Chat sync stopped. The local chat folder has an unexpected item (.DS_Store). Local chats were kept.")
        XCTAssertFalse(fixture.driver.enabled)
        XCTAssertEqual(try Data(contentsOf: unexpected), bytes)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
        XCTAssertFalse(names.contains { $0 == "chat-sync-v1.json" || $0.hasPrefix("chat-sync-backup-") })
    }

    func testChatSyncSwitchContinuesAfterInitialHostedHandshake() async throws {
        let fixture = try await ChatSwitchFixture(now: { .now }, verifyHosted: false)
        defer { fixture.dispose() }
        let scoped = try makeGrant(issuer: fixture.connection.issuer, owner: "owner-a", tokenLetter: "B", scope: .chatSync)
        await fixture.connection.client.setGrant(scoped)
        XCTAssertNil(fixture.connection.store.hostedSession?.handshake)
        fixture.enable()
        await fixture.connection.store.hostedSession?.waitForCurrentOperation()
        fixture.activate()
        await eventually { fixture.driver.enabled }
        let starts = await fixture.connection.client.starts.count
        XCTAssertEqual(starts, 2)
        XCTAssertNotEqual(fixture.driver.notice, "Check the hosted connection, then turn on chat sync.")
    }

    func testChatSyncSwitchCannotContinueInitialHandshakeAfterProfileChanges() async throws {
        let gate = PausedChatSwitchHandshake(succeeds: true)
        let fixture = try await ChatSwitchFixture(now: { .now }, verifyHosted: false, handshake: gate)
        defer { fixture.dispose() }
        let other = try await chatSwitchFixture()
        defer { other.dispose() }
        fixture.enable()
        fixture.activate(library: other.library)
        await gate.resume()
        await fixture.connection.store.hostedSession?.waitForCurrentOperation()
        await Task.yield()
        XCTAssertFalse(fixture.driver.isEnabling)
        XCTAssertFalse(fixture.driver.enabled)
        let starts = await fixture.connection.client.starts.count
        XCTAssertEqual(starts, 1)
    }

    func testChatSyncSwitchExplainsExpiredGrantWithVerifiedHandshake() async throws {
        let clock = ChatSwitchClock()
        let fixture = try await chatSwitchFixture(now: { clock.now })
        defer { fixture.dispose() }
        clock.advance(by: 601)
        XCTAssertTrue(fixture.connection.store.hostedSession?.advertisesChatSync == true)
        fixture.enable()
        XCTAssertEqual(fixture.driver.notice, "Your sign-in has expired. Sign in again to turn on chat sync.")
        XCTAssertFalse(fixture.driver.enabled)
        let starts = await fixture.connection.client.starts.count
        XCTAssertEqual(starts, 1)
    }

    func testChatSyncSwitchExplainsBusyConnection() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        fixture.connection.browser.hold = true
        fixture.connection.store.authorizeVaultSync()
        await eventually { fixture.connection.browser.pending != nil }
        fixture.enable()
        XCTAssertEqual(fixture.driver.notice, "An account operation is in progress. Try again when it finishes.")
        XCTAssertFalse(fixture.driver.enabled)
        fixture.connection.store.cancelSignIn()
        await fixture.connection.store.waitForCurrentOperation()
    }

    func testChatSyncSwitchExplainsMissingConsentAfterBrowserReturns() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        let unscoped = try makeGrant(issuer: fixture.connection.issuer, owner: "owner-a", tokenLetter: "B")
        await fixture.connection.client.setGrant(unscoped)
        fixture.enable()
        await fixture.connection.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.driver.notice, "The server did not grant chat sync permission. Turn on the switch to try again.")
        XCTAssertFalse(fixture.driver.enabled)
        XCTAssertEqual(fixture.connection.store.connected?.credentialKey, fixture.connection.grant.session.credentialKey)
    }

    func testEnabledChatSyncReportsMissingPermissionAfterDeviceLinkOnlySignIn() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        let binding = NativeChatSyncCoordinator.Binding(key: fixture.connection.grant.session.key, profile: fixture.library.ownerID)
        let coordinator = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})

        let sameAccount = try makeGrant(issuer: fixture.connection.issuer, owner: "owner-a", tokenLetter: "C", scope: .deviceLink)
        fixture.connection.store.rememberedConsent = { _ in [.deviceLink, .chatSync] }
        await fixture.connection.client.advertiseDeviceLink()
        await fixture.connection.client.setGrant(sameAccount)
        fixture.connection.store.connect(to: fixture.connection.issuer.rawValue)
        await fixture.connection.store.waitForCurrentOperation()
        let hosted = try XCTUnwrap(fixture.connection.store.hostedSession)
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        fixture.activate()
        await eventually {
            fixture.driver.needsChatSyncPermission(connection: fixture.connection.store, library: fixture.library)
        }
        XCTAssertTrue(fixture.driver.enabled)
        XCTAssertTrue(fixture.driver.needsChatSyncPermission(connection: fixture.connection.store, library: fixture.library))
        fixture.driver.setEnabled(false, connection: fixture.connection.store, library: fixture.library)
        await eventually { !fixture.driver.enabled && !fixture.driver.isSyncing }
        let remembered = await fixture.driver.wantsChatSyncConsent(for: sameAccount.session.key, library: fixture.library)
        XCTAssertFalse(remembered)
    }

    func testChatSyncSwitchWaitsAndReportsCancellation() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        fixture.connection.browser.hold = true
        fixture.enable()
        await eventually { fixture.connection.browser.pending != nil }
        XCTAssertEqual(fixture.driver.notice, "Waiting for approval in your browser…")
        XCTAssertFalse(fixture.driver.enabled)
        fixture.connection.store.cancelSignIn()
        await fixture.connection.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.driver.notice, "Chat sync approval was cancelled.")
        XCTAssertFalse(fixture.driver.enabled)
    }

    func testChatSyncSwitchWaitsAndReportsTimeout() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        fixture.connection.browser.hold = true
        await fixture.connection.client.setTransactionLifetime(0.15)
        fixture.enable()
        await eventually { fixture.connection.browser.pending != nil }
        XCTAssertEqual(fixture.driver.notice, "Waiting for approval in your browser…")
        await fixture.connection.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.driver.notice, "Chat sync approval timed out. Turn on the switch to try again.")
        XCTAssertFalse(fixture.driver.enabled)
    }

    func testChatSyncSwitchCompletesAfterSameSelectionGetsNewGrantAndHandshake() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        let scoped = try makeGrant(issuer: fixture.connection.issuer, owner: "owner-a", tokenLetter: "B", scope: .chatSync)
        await fixture.connection.client.setGrant(scoped)
        fixture.enable()
        await fixture.connection.store.waitForCurrentOperation()
        fixture.activate()
        await fixture.connection.store.hostedSession?.waitForCurrentOperation()
        fixture.activate()
        await eventually { fixture.driver.enabled }
        let starts = await fixture.connection.client.starts.count
        XCTAssertEqual(starts, 2)
    }

    func testChatSyncSwitchCannotCarryConsentIntoAnotherLocalProfile() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        let other = try await chatSwitchFixture()
        defer { other.dispose() }
        fixture.connection.browser.hold = true
        let scoped = try makeGrant(issuer: fixture.connection.issuer, owner: "owner-a", tokenLetter: "B", scope: .chatSync)
        await fixture.connection.client.setGrant(scoped)
        fixture.enable()
        await eventually { fixture.connection.browser.pending != nil }
        fixture.activate(library: other.library)
        let url = try await fixture.connection.client.callback()
        let continuation = fixture.connection.browser.pending
        fixture.connection.browser.pending = nil
        continuation?.resume(returning: url)
        await fixture.connection.store.waitForCurrentOperation()
        fixture.activate(library: other.library)
        await fixture.connection.store.hostedSession?.waitForCurrentOperation()
        fixture.activate(library: other.library)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(fixture.driver.enabled)
        let binding = NativeChatSyncCoordinator.Binding(key: scoped.session.key, profile: other.library.ownerID)
        let status = try await NativeChatSyncCoordinator(storage: other.storage).status(for: binding)
        XCTAssertFalse(status.enabled)
    }

    func testChatSyncSwitchRevocationBeforeJournalPublishLeavesEnrollmentOff() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        let worker = NativeChatSyncCoordinator(storage: fixture.storage)
        let binding = NativeChatSyncCoordinator.Binding(key: fixture.connection.grant.session.key, profile: fixture.library.ownerID)
        let selection = NativeMemoryVault.Lease()
        let checks = ChatSwitchAuthorizationChecks()
        do {
            _ = try await worker.setEnabled(true, binding: binding, authorize: {
                if checks.record() == 2 { selection.revoke() }
            }, selection: selection)
            XCTFail("A selection revoked before journal publication must not enable chat sync.")
        } catch NativeMemoryVault.Failure.unavailable {
            let status = try await worker.status(for: binding)
            XCTAssertFalse(status.enabled)
        }
    }

    private func chatSwitchFixture(now: @escaping @Sendable () -> Date = { .now }) async throws -> ChatSwitchFixture {
        let fixture = try await ChatSwitchFixture(now: now)
        await eventually { fixture.connection.store.hostedSession?.advertisesChatSync == true }
        return fixture
    }

    func testHostedSessionIsInstalledOnlyForVerifiedAccountAndInvalidatedOnSignOut() async throws {
        let fixture = try ConnectionFixture()
        XCTAssertNil(fixture.store.hostedSession)
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let hosted = try XCTUnwrap(fixture.store.hostedSession)
        XCTAssertEqual(hosted.credentialKey, fixture.grant.session.credentialKey)
        XCTAssertNil(hosted.handshake)
        fixture.store.signOut()
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.hostedSession)
        hosted.checkConnection()
        XCTAssertTrue(hosted.hasError)
        XCTAssertFalse(hosted.isRunning)
    }

    func testSignOutRemovesOnlyTheActiveRavenIdentityFromDisk() async throws {
        let login = try ConnectionFixture()
        let folder = try RavenIdentityFixture.directory()
        let metadata = NativeAccountMetadataStore(rootURL: folder.root)
        // The wire reports expiry at millisecond precision. Use a stable wire timestamp
        // when exercising metadata readback against a real file.
        let expiresAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 600)
        let original = login.grant.session
        let session = try NativeSession(issuer: original.issuer, sessionId: original.sessionId, account: original.account,
                                        expiresAt: expiresAt, capabilities: original.capabilities)
        await login.client.setGrant(.init(session: session, accessToken: login.grant.accessToken))
        let store = NativeConnectionStore(client: login.client, handshakeClient: ScopedFeaturesHandshake(),
            vault: login.vault, metadata: metadata, browser: login.browser, installationID: TestInstallationID(value: nil))
        store.connect(to: login.issuer.rawValue)
        await store.waitForCurrentOperation()
        let scope = try XCTUnwrap(store.connected?.credentialKey, store.notice ?? "The synthetic sign-in should complete")
        let other = try RavenIdentityFixture.grant(owner: "other").session.credentialKey
        let png = try RavenIdentityFixture.png()
        let entry = NativeRavenIdentityCacheEntry(identity: RavenIdentityFixture.profile(name: "Juniper", png: png), picture: png)
        try await metadata.saveRavenIdentity(entry, for: scope, lease: .init())
        try await metadata.saveRavenIdentity(entry, for: other, lease: .init())
        store.ravenIdentity.bind(scope: scope, grantID: nil, support: nil, client: nil)
        try await RavenIdentityFixture.wait { store.ravenIdentity.presentation(for: scope).picture != nil }
        store.signOut()
        await store.waitForCurrentOperation()
        XCTAssertNil(store.connected)
        XCTAssertEqual(store.ravenIdentity.presentation(for: scope).name, "Raven")
        let removed = try await metadata.readRavenIdentity(for: scope)
        let retained = try await metadata.readRavenIdentity(for: other)
        XCTAssertNil(removed)
        XCTAssertEqual(retained?.picture, png)
    }

    func testSharingRequiresExplicitConsentAndDoesNotReplaceSavedAccountOrVaultGrant() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let hosted = try XCTUnwrap(fixture.store.hostedSession)
        fixture.store.authorizeSharing()
        await fixture.store.waitForCurrentOperation()
        let attemptsBeforeHandshake = await fixture.client.starts.count
        XCTAssertEqual(attemptsBeforeHandshake, 1)
        XCTAssertNil(hosted.shareAccess())
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()

        let vaultGrant = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "V", scope: .vaultSync)
        await fixture.client.setGrant(vaultGrant)
        fixture.store.authorizeVaultSync()
        await fixture.store.waitForCurrentOperation()
        let consentedHosted = try XCTUnwrap(fixture.store.hostedSession)
        consentedHosted.checkConnection(checkEvents: false)
        await consentedHosted.waitForCurrentOperation()
        XCTAssertNotNil(consentedHosted.vaultAccess())

        let shareGrant = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "S", scope: .share)
        await fixture.client.setGrant(shareGrant)
        fixture.store.authorizeSharing()
        await fixture.store.waitForCurrentOperation()
        XCTAssertTrue(fixture.store.hostedSession === consentedHosted)
        XCTAssertNotNil(consentedHosted.shareAccess())
        XCTAssertNotNil(consentedHosted.vaultAccess())
        let scopes = await fixture.client.starts.map(\.consentScope)
        let tokens = await fixture.vault.values
        let saved = try await fixture.metadata.load()
        XCTAssertEqual(scopes, [nil, .vaultSync, .share])
        XCTAssertEqual(Set(tokens.keys), [vaultGrant.session.credentialKey])
        XCTAssertEqual(saved, [NativeStoredAccount(session: vaultGrant.session)])
        XCTAssertEqual(fixture.store.connected?.credentialKey, vaultGrant.session.credentialKey)

        let read = try XCTUnwrap(consentedHosted.shareAccess())
        XCTAssertEqual(consentedHosted.presentShareError(NativeShareError.serviceDisabled, generation: read.generation),
                       "Sharing is off on this Cloud server")
        fixture.store.authorizeSharing()
        await fixture.store.waitForCurrentOperation()
        let scopesAfterDisable = await fixture.client.starts.map(\.consentScope)
        XCTAssertEqual(scopesAfterDisable, scopes)
        XCTAssertNil(consentedHosted.shareAccess())
        XCTAssertNotNil(consentedHosted.vaultAccess())
    }

    func testWrongOwnerIssuerAndScopeCannotReplaceOrPersistSharingGrant() async throws {
        for (sameIssuer, owner, scope) in [(true, "owner-b", NativeHostedConsentScope.share),
                                           (false, "owner-a", .share), (true, "owner-a", .vaultSync)] {
            let fixture = try ConnectionFixture()
            fixture.store.connect(to: fixture.issuer.rawValue)
            await fixture.store.waitForCurrentOperation()
            let hosted = try XCTUnwrap(fixture.store.hostedSession)
            hosted.checkConnection(checkEvents: false)
            await hosted.waitForCurrentOperation()
            XCTAssertTrue(hosted.canRequestShareConsent)
            let issuer = sameIssuer ? fixture.issuer : try NativeIssuer("https://foreign.example")
            let mismatch = try makeGrant(issuer: issuer, owner: owner, tokenLetter: "S", scope: scope)
            await fixture.client.setGrant(mismatch)
            fixture.store.authorizeSharing()
            await fixture.store.waitForCurrentOperation()
            XCTAssertTrue(fixture.store.hasError)
            XCTAssertNil(hosted.shareAccess())
            XCTAssertEqual(fixture.store.connected?.credentialKey, fixture.grant.session.credentialKey)
            let tokens = await fixture.vault.values
            XCTAssertEqual(Set(tokens.keys), [fixture.grant.session.credentialKey])
        }
    }

    func testAccountNoticeShowsEachFailureStageAndNumericStatus() async throws {
        for stage in NativeAuthDiagnostic.Stage.allCases {
            let fixture = try ConnectionFixture()
            let status: NativeAuthStatus = [.keychainWrite, .keychainRemove].contains(stage) ? .osStatus(-34018) : .http(503)
            switch stage {
            case .exchange: await fixture.client.failExchange(status)
            case .keychainWrite: await fixture.vault.failWrites(status)
            case .transactionCancel:
                fixture.browser.failure = CancellationError()
                await fixture.client.failCancellation(status)
            case .sessionRevoke:
                await fixture.vault.failWrites()
                await fixture.client.failRevocation(status)
            case .keychainRemove:
                await fixture.vault.failWrites()
                await fixture.vault.failRemoval(status)
            }
            fixture.store.connect(to: fixture.issuer.rawValue)
            await fixture.store.waitForCurrentOperation()
            XCTAssertTrue(fixture.store.notice?.contains(NativeAuthDiagnostic(stage: stage, status: status).message) == true, "Missing safe stage/status for \(stage)")
            XCTAssertNil(fixture.store.connected)
            XCTAssertTrue(fixture.store.accounts.isEmpty)
            XCTAssertFalse(fixture.store.notice?.contains(fixture.issuer.rawValue) == true)
            XCTAssertFalse(fixture.store.notice?.contains(fixture.grant.session.account.email) == true)
        }
    }

    func testCleanupDiagnosticsRetainOriginalWriteFailureAndAllCleanupFailures() async throws {
        let fixture = try ConnectionFixture()
        await fixture.vault.failWrites(NativeAuthStatus.osStatus(-34018))
        await fixture.client.failCancellation(NativeAuthStatus.http(502))
        await fixture.client.failRevocation(NativeAuthStatus.http(503))
        await fixture.vault.failRemoval(NativeAuthStatus.osStatus(-25293))
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        for diagnostic in [NativeAuthDiagnostic(stage: .keychainWrite, status: .osStatus(-34018)),
                           .init(stage: .transactionCancel, status: .http(502)),
                           .init(stage: .sessionRevoke, status: .http(503)),
                           .init(stage: .keychainRemove, status: .osStatus(-25293))] {
            XCTAssertTrue(fixture.store.notice?.contains(diagnostic.message) == true)
        }
        XCTAssertTrue(fixture.store.notice?.contains("cleanup could not be confirmed") == true)
        XCTAssertNil(fixture.store.connected)
    }

    func testSafeDiagnosticLogMatchesAccountDetailsAndNeverInspectsUnknownErrors() async throws {
        let fixture = try ConnectionFixture()
        var logged: [NativeAuthDiagnostic] = []
        let store = NativeConnectionStore(client: fixture.client, vault: fixture.vault, metadata: fixture.metadata,
            browser: fixture.browser, diagnosticLog: { logged.append($0) })
        await fixture.client.failExchange(NSError(domain: "SECRET callback-url account-id", code: -34018,
            userInfo: [NSLocalizedDescriptionKey: "SECRET token code email response-body"]))
        await fixture.client.failCancellation(NativeAuthStatus.http(503))
        store.connect(to: fixture.issuer.rawValue)
        await store.waitForCurrentOperation()
        XCTAssertEqual(logged, [.init(stage: .exchange, status: nil), .init(stage: .transactionCancel, status: .http(503))])
        XCTAssertEqual(store.diagnostics, logged)
        for diagnostic in logged {
            XCTAssertTrue(store.notice?.contains(diagnostic.message) == true)
            XCTAssertFalse(diagnostic.message.contains("SECRET"))
            XCTAssertFalse(diagnostic.message.contains("-34018"), "Unknown NSError codes are not OSStatus authority.")
        }
        XCTAssertTrue(store.hasError)
        XCTAssertFalse(store.notice?.contains("SECRET") == true)
    }

    func testSignOutAndSavedAccountRemovalShowTheirExactSafeStages() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        await fixture.vault.failRemoval(NativeAuthStatus.osStatus(-25293))
        await fixture.client.failRevocation(NativeAuthStatus.http(503))
        fixture.store.signOut()
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.diagnostics, [.init(stage: .keychainRemove, status: .osStatus(-25293)), .init(stage: .sessionRevoke, status: .http(503))])
        XCTAssertNil(fixture.store.connected)
        fixture.store.removeSavedAccount(try XCTUnwrap(fixture.store.accounts.first))
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.diagnostics, [.init(stage: .keychainRemove, status: .osStatus(-25293))], "Starting another operation clears prior diagnostics.")
        XCTAssertTrue(fixture.store.notice?.contains("keychainRemove OSStatus -25293") == true)
    }

    func testControlledIdentityErrorsKeepTheirSpecificSafeNotices() async throws {
        for error in [NativeIdentityError.transportUnavailable, .serverRejected, .invalidResponse] {
            let fixture = try ConnectionFixture()
            await fixture.client.failStart(error)
            fixture.store.connect(to: fixture.issuer.rawValue)
            await fixture.store.waitForCurrentOperation()
            XCTAssertEqual(fixture.store.notice, error.localizedDescription)
            XCTAssertTrue(fixture.store.hasError)
            XCTAssertNil(fixture.store.connected)
            let writes = await fixture.vault.saveCount
            XCTAssertEqual(writes, 0)
        }
    }

    func testUnclassifiedErrorDoesNotExposeItsDescription() async throws {
        let fixture = try ConnectionFixture()
        await fixture.client.failStart(NSError(domain: "fixture", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "SECRET diagnostic with private callback contents"]))
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.notice, "Could not connect securely. Check that this server supports Fusion native sign-in, then try again.")
        XCTAssertFalse(fixture.store.notice?.contains("SECRET") == true)
        let writes = await fixture.vault.saveCount
        XCTAssertEqual(writes, 0)
    }

    func testRateLimitOnStartExchangeAndRefreshShowsMessageAndKeepsDiagnostic() async throws {
        let tooMany = "Too many devices are signed in to this account. Sign out of one you don't use, then try again."
        let fallback = "Your Fusion server is busy. Try again in a minute."
        let forbidden = "Check that this server supports Fusion native sign-in"
        let jsonBody = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1,
            "error": ["code": "too_many_sessions", "message": tooMany, "retryable": false],
        ])
        let now = Date()

        final class LoopbackState: @unchecked Sendable {
            private let lock = NSLock()
            private var issuer = ""
            private var blockedPath = "/api/native/v1/auth/start"
            func setIssuer(_ value: String) { lock.lock(); issuer = value; lock.unlock() }
            func setBlockedPath(_ value: String) { lock.lock(); blockedPath = value; lock.unlock() }
            func snapshot() -> (issuer: String, blockedPath: String) {
                lock.lock(); defer { lock.unlock() }
                return (issuer, blockedPath)
            }
        }

        final class InertBrowser: NativeBrowserAuthenticating {
            func authenticate(at url: URL, callbackScheme: String) async throws -> URL {
                throw NativeIdentityError.invalidCallback
            }
            func cancel() {}
        }

        for (withBody, expected) in [(true, tooMany), (false, fallback)] {
            let rateContentType = withBody ? "application/json" : nil
            let rateBody = withBody ? jsonBody : Data()
            let state = LoopbackState()
            let server = try await NativeAuthLoopbackServer { path in
                let current = state.snapshot()
                if path == current.blockedPath {
                    return (429, rateContentType, rateBody)
                }
                if path == "/api/native/v1/capabilities" {
                    let payload: [String: Any] = [
                        "protocolVersion": 1,
                        "issuer": current.issuer,
                        "supportedProtocolVersions": [1],
                        "authentication": ["method": "browser-pkce-broker", "refreshSupported": true],
                        "capabilities": NativeCapability.allCases.map(\.rawValue),
                    ]
                    let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
                    return (200, "application/json", data)
                }
                if path == "/api/native/v1/auth/cancel" {
                    return (204, nil, Data())
                }
                return (500, nil, Data())
            }
            defer { server.stop() }
            let issuer = try NativeIssuer("http://127.0.0.1:\(server.port)")
            state.setIssuer(issuer.rawValue)

            let client = URLSessionNativeAuthClient(transport: CookieFreeNativeHTTPTransport(reportsHTTPStatus: true), now: { now })
            let vault = KeychainNativeCredentialVault(backend: SignOutMemoryKeychain())
            let metadata = ConnectionMetadata()
            let browser = InertBrowser()
            let store = NativeConnectionStore(client: client, handshakeClient: ScopedFeaturesHandshake(),
                                              vault: vault, metadata: metadata, browser: browser, now: { now })

            // 1. /auth/start returns 429 over loopback
            store.connect(to: issuer.rawValue)
            await store.waitForCurrentOperation()
            XCTAssertTrue(store.hasError)
            XCTAssertEqual(store.notice, expected)
            XCTAssertFalse(store.notice?.contains(forbidden) == true)
            XCTAssertNil(store.connected)

            // 2. /auth/refresh returns 429 during reconnect over loopback
            state.setBlockedPath("/api/native/v1/auth/refresh")
            let session = try NativeSession(
                issuer: issuer,
                sessionId: UUID(),
                account: NativeAccount(ownerId: "owner-429", displayName: "Fixture", email: "fixture@example.com"),
                expiresAt: now.addingTimeInterval(-30),
                capabilities: NativeCapability.allCases
            )
            let refreshCred = try NativeRefreshCredential("fnr1_" + String(repeating: "r", count: 43), expiresAt: now.addingTimeInterval(1800))
            let creds = try NativeSessionCredentials(
                accessToken: NativeAccessToken("fna1_" + String(repeating: "a", count: 43)),
                refreshCredential: refreshCred
            )
            try await vault.saveCredentials(creds, for: session.credentialKey)
            let stored = NativeStoredAccount(session: session)
            try await metadata.upsert(stored)
            store.reconnect(stored)
            await store.waitForCurrentOperation()
            XCTAssertFalse(store.hasError)
            XCTAssertNil(store.notice)
            XCTAssertEqual(store.connected, session)
            let saved = try await vault.loadCredentials(for: session.credentialKey)
            XCTAssertEqual(saved, creds)
        }

        // 3. /auth/exchange returns 429 (with body, without body, and raw NativeAuthStatus.http(429)) — keeps bracketed diagnostic
        for (error, expectedPrefix) in [
            (NativeAuthRateLimitError(serverMessage: tooMany) as any Error, tooMany),
            (NativeAuthRateLimitError(serverMessage: nil) as any Error, fallback),
            (NativeAuthStatus.http(429) as any Error, fallback),
        ] {
            let fixture = try ConnectionFixture()
            await fixture.client.failExchange(error)
            fixture.store.connect(to: fixture.issuer.rawValue)
            await fixture.store.waitForCurrentOperation()
            XCTAssertTrue(fixture.store.hasError)
            XCTAssertEqual(fixture.store.diagnostics, [NativeAuthDiagnostic(stage: .exchange, status: .http(429))])
            XCTAssertEqual(fixture.store.notice, "\(expectedPrefix) Diagnostic: [exchange HTTP 429].")
            XCTAssertFalse(fixture.store.notice?.contains(forbidden) == true)
            XCTAssertNil(fixture.store.connected)
        }
    }

    func testBrowserPresentationFailuresHaveSpecificNoticesAndCancelWithoutCredentials() async throws {
        for (error, message) in [
            (NativeBrowserAuthentication.PresentationError.noWindow, "Could not open browser sign-in because no Fusion window is available. Open Settings and try again."),
            (.alreadyRunning, "Browser sign-in is already open. Finish or cancel it before trying again."),
            (.couldNotStart, "macOS could not start browser sign-in. Bring Fusion to the front and try again."),
            (.failed, "Browser sign-in could not finish. Try again.")
        ] {
            let fixture = try ConnectionFixture()
            fixture.browser.failure = error
            fixture.store.connect(to: fixture.issuer.rawValue)
            await fixture.store.waitForCurrentOperation()
            XCTAssertEqual(fixture.store.notice, message)
            XCTAssertTrue(fixture.store.hasError)
            XCTAssertNil(fixture.store.connected)
            let cancellations = await fixture.client.cancelCount
            let writes = await fixture.vault.saveCount
            XCTAssertEqual(cancellations, 1)
            XCTAssertEqual(writes, 0)
            XCTAssertTrue(fixture.store.accounts.isEmpty)
        }
    }

    func testBrowserPresentationCleanupFailureKeepsCredentialCleanupWarning() async throws {
        let fixture = try ConnectionFixture()
        fixture.browser.failure = NativeBrowserAuthentication.PresentationError.noWindow
        await fixture.client.failCancellation()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.notice, "Connection failed. Credential cleanup could not be confirmed; do not use this saved session. Remote access may remain until that sign-in ends on the server. Diagnostic: [transactionCancel status unavailable].")
        let writes = await fixture.vault.saveCount
        XCTAssertEqual(writes, 0)
    }

    func testBrowserCancellationStillUsesCancellationNotice() async throws {
        let fixture = try ConnectionFixture()
        fixture.browser.failure = CancellationError()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.notice, "Sign-in cancelled.")
        XCTAssertFalse(fixture.store.hasError)
        let writes = await fixture.vault.saveCount
        XCTAssertEqual(writes, 0)
    }

    func testCancel429ReportsOnlyLocalCancellationAndSafeStatus() async throws {
        let fixture = try ConnectionFixture()
        fixture.browser.failure = CancellationError()
        await fixture.client.failCancellation(NativeAuthStatus.http(429))
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.notice,
            "Sign-in cancelled locally. Remote cancellation could not be confirmed; remote access may remain until that sign-in ends on the server. Diagnostic: [transactionCancel HTTP 429].")
        XCTAssertEqual(fixture.store.diagnostics, [.init(stage: .transactionCancel, status: .http(429))])
        XCTAssertNil(fixture.store.connected)
        XCTAssertTrue(fixture.store.accounts.isEmpty)
    }

    func testRevokeRefusalReportsLocalSignOutWithoutClaimingRemoteRevocation() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        await fixture.client.failRevocation(NativeAuthStatus.http(503))
        fixture.store.signOut()
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.notice,
            "Signed out locally. Remote revocation was not confirmed; remote access may remain until that sign-in ends on the server. Diagnostic: [sessionRevoke HTTP 503].")
        XCTAssertEqual(fixture.store.diagnostics, [.init(stage: .sessionRevoke, status: .http(503))])
        XCTAssertNil(fixture.store.connected)
        let credential = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        XCTAssertNil(credential)
    }

    func testNonFusionCapabilitiesStopsBeforeBrowserAndShowsAddressError() async throws {
        let fixture = try ConnectionFixture()
        await fixture.client.failCapabilities()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertEqual(fixture.store.notice, "That address isn't a Fusion server.")
        let starts = await fixture.client.starts
        XCTAssertTrue(starts.isEmpty)
    }

    func testDifferentServerDoesNotChangeLiveSessionWithoutConfirmation() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let other = try NativeIssuer("https://second.fusion.example")
        await fixture.client.setGrant(try makeGrant(issuer: other, owner: "owner-a", tokenLetter: "B"))
        fixture.store.connect(to: other.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected, fixture.grant.session)
        let starts = await fixture.client.starts
        let revoked = await fixture.client.revoked
        XCTAssertEqual(starts.count, 1)
        XCTAssertTrue(revoked.isEmpty)
    }

    func testLocalChatLibraryStartsWithoutAHostedRequestWithOrWithoutASavedServer() async throws {
        let suite = "FusionWorksAlone-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try ConnectionFixture()
        let transport = WorksAloneTransport()
        let unreachable = try NativeIssuer("http://127.0.0.1:1")
        for address in ["", unreachable.rawValue] {
            let connection = NativeConnectionStore(client: URLSessionNativeAuthClient(transport: transport),
                handshakeClient: URLSessionNativeHostedHandshakeClient(transport: transport),
                vault: fixture.vault, metadata: fixture.metadata, browser: fixture.browser, serverDefaults: defaults)
            XCTAssertEqual(connection.serverAddress, address)
            connection.startSessionRenewal()
            let device = NativeDeviceServices(rootURL: try disposablePath("works-alone"))
            await device.start()
            await connection.waitForCurrentOperation()
            XCTAssertEqual(device.state, .ready)
            let library = try XCTUnwrap(device.chats)
            let thread = try await library.createThread()
            XCTAssertEqual(library.thread(id: thread.id), thread)
            XCTAssertNil(connection.connected)
            XCTAssertNil(connection.notice)
            XCTAssertFalse(connection.isBusy)
            let requests = await transport.hosts
            XCTAssertEqual(requests, [])
            if address.isEmpty { connection.restoreLegacySyncServer(unreachable) }
        }
    }

    func testFreshServerFieldAndLegacySavedSessionWithoutBrowser() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "Fusion72Y-" + UUID().uuidString))
        let fixture = try ConnectionFixture()
        let legacy = try makeGrant(issuer: NativeIssuer("https://home.fusion.example"), owner: "owner-a",
                                   tokenLetter: "M", scope: .chatSync)
        await fixture.client.setGrant(legacy)
        try await fixture.metadata.upsert(.init(session: legacy.session))
        try await fixture.vault.save(legacy.accessToken, for: legacy.session.credentialKey)
        let store = NativeConnectionStore(client: fixture.client, handshakeClient: ScopedFeaturesHandshake(),
            vault: fixture.vault, metadata: fixture.metadata, browser: fixture.browser, serverDefaults: defaults)
        XCTAssertEqual(store.serverAddress, "")
        store.loadAccounts()
        await store.waitForCurrentOperation()
        XCTAssertEqual(store.connected, legacy.session)
        XCTAssertEqual(store.serverAddress, legacy.session.issuer.rawValue)
        XCTAssertFalse(store.needsFreshChatSyncOptIn(for: legacy.session.issuer))
        XCTAssertNil(store.pendingServerSwitch)
        let starts = await fixture.client.starts
        XCTAssertTrue(starts.isEmpty)
        store.signOut()
        await store.waitForCurrentOperation()
        let reopened = NativeConnectionStore(client: fixture.client, vault: fixture.vault,
            metadata: fixture.metadata, browser: fixture.browser, serverDefaults: defaults)
        XCTAssertNil(reopened.connected)
        XCTAssertEqual(reopened.serverAddress, legacy.session.issuer.rawValue)
    }

    func testValidatedServerSwitchRetiresOnlyOldSessionAndPersistsFreshOptInGate() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "Fusion72Y-" + UUID().uuidString))
        let fixture = try ConnectionFixture()
        let store = NativeConnectionStore(client: fixture.client, vault: fixture.vault,
            metadata: fixture.metadata, browser: fixture.browser, serverDefaults: defaults)
        store.connect(to: fixture.issuer.rawValue)
        await store.waitForCurrentOperation()

        let target = try makeGrant(issuer: NativeIssuer("https://new.fusion.example"), owner: "owner-a", tokenLetter: "B")
        await fixture.client.setGrant(target)
        store.connect(to: target.session.issuer.rawValue)
        let request = try XCTUnwrap(store.pendingServerSwitch)
        XCTAssertEqual(request.title, "Switch to new.fusion.example?")
        XCTAssertEqual(request.message, "You'll be signed out of fusion.example. Chats on this Mac stay here.")
        store.cancelServerSwitch(request)
        store.confirmServerSwitch(request)
        XCTAssertEqual(store.connected, fixture.grant.session)

        store.connect(to: target.session.issuer.rawValue)
        store.confirmServerSwitch(try XCTUnwrap(store.pendingServerSwitch))
        await store.waitForCurrentOperation()
        XCTAssertEqual(store.connected, target.session)
        XCTAssertFalse(try XCTUnwrap(store.connected).hasChatSyncConsent)
        XCTAssertEqual(store.serverAddress, target.session.issuer.rawValue)
        XCTAssertTrue(store.needsFreshChatSyncOptIn(for: target.session.issuer))
        let oldToken = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        XCTAssertNil(oldToken)
        let revoked = await fixture.client.revoked
        XCTAssertEqual(revoked, [fixture.grant.accessToken])
        let reopened = NativeConnectionStore(client: fixture.client, vault: fixture.vault,
            metadata: fixture.metadata, browser: fixture.browser, serverDefaults: defaults)
        XCTAssertEqual(reopened.serverAddress, target.session.issuer.rawValue)
        XCTAssertTrue(reopened.needsFreshChatSyncOptIn(for: target.session.issuer))
    }

    func testInvalidConfirmedTargetDoesNotRetireOldServer() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        await fixture.client.failCapabilities()
        fixture.store.connect(to: "https://wrong.fusion.example")
        fixture.store.confirmServerSwitch(try XCTUnwrap(fixture.store.pendingServerSwitch))
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected, fixture.grant.session)
        XCTAssertEqual(fixture.store.serverAddress, fixture.issuer.rawValue)
        XCTAssertEqual(fixture.store.notice, "That address isn't a Fusion server.")
        let revoked = await fixture.client.revoked
        XCTAssertTrue(revoked.isEmpty)
    }

    func testSwitchReportsUnconfirmedRevocationOfOldServer() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let target = try makeGrant(issuer: NativeIssuer("https://new.fusion.example"), owner: "owner-a", tokenLetter: "B")
        await fixture.client.setGrant(target)
        await fixture.client.failRevocation()
        fixture.store.connect(to: target.session.issuer.rawValue)
        fixture.store.confirmServerSwitch(try XCTUnwrap(fixture.store.pendingServerSwitch))
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected, target.session)
        XCTAssertTrue(fixture.store.notice?.contains("Remote revocation was not confirmed.") == true)
    }

    func testLegacyEnabledJournalRestoresServerEvenWithoutAccountMetadata() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        let legacy = fixture.connection
        let worker = NativeChatSyncCoordinator(storage: fixture.storage)
        let binding = NativeChatSyncCoordinator.Binding(key: legacy.grant.session.key, profile: fixture.library.ownerID)
        _ = try await worker.setEnabled(true, binding: binding, authorize: {})
        legacy.store.signOut()
        await legacy.store.waitForCurrentOperation()
        let restarted = NativeConnectionStore(client: legacy.client, vault: legacy.vault,
            metadata: legacy.metadata, browser: legacy.browser)
        restarted.loadAccounts()
        await restarted.waitForCurrentOperation()
        let driver = NativeChatSyncDriver()
        driver.activate(driver.input(connection: restarted, library: fixture.library),
            connection: restarted, library: fixture.library)
        await eventually { restarted.serverAddress == legacy.issuer.rawValue }
        XCTAssertNil(restarted.connected)
        XCTAssertFalse(driver.enabled)
        XCTAssertFalse(restarted.needsFreshChatSyncOptIn(for: legacy.issuer))
        let starts = await legacy.client.starts
        XCTAssertEqual(starts.count, 1)
    }

    func testSwitchToPreviouslyEnrolledAndConsentedServerKeepsSyncOff() async throws {
        let fixture = try await chatSwitchFixture()
        defer { fixture.dispose() }
        let old = fixture.connection
        let target = try makeGrant(issuer: NativeIssuer("https://registered.fusion.example"), owner: "owner-a",
                                   tokenLetter: "B", scope: .chatSync)
        let worker = NativeChatSyncCoordinator(storage: fixture.storage)
        let binding = NativeChatSyncCoordinator.Binding(key: target.session.key, profile: fixture.library.ownerID)
        _ = try await worker.setEnabled(true, binding: binding, authorize: {})
        await old.client.setGrant(target)
        let saved = NativeStoredAccount(session: target.session)
        try await old.metadata.upsert(saved)
        try await old.vault.save(target.accessToken, for: target.session.credentialKey)
        old.store.reconnect(saved)
        old.store.confirmServerSwitch(try XCTUnwrap(old.store.pendingServerSwitch))
        await old.store.waitForCurrentOperation()
        old.store.hostedSession?.checkConnection(checkEvents: false)
        await old.store.hostedSession?.waitForCurrentOperation()
        fixture.activate()
        XCTAssertEqual(old.store.connected, target.session)
        let gated = fixture.driver.input(connection: old.store, library: fixture.library)
        XCTAssertTrue(gated.advertised && gated.consented && gated.needsFreshOptIn)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(fixture.driver.enabled)
        XCTAssertFalse(fixture.driver.isSyncing)
        let stored = try await worker.status(for: binding)
        XCTAssertTrue(stored.enabled, "The switch must preserve the stored issuer journal behind the opt-in gate")
    }

    func testSelectedOrganizationSurvivesRestartReconnectWithoutBrowserSignIn() async throws {
        let fixture = try ConnectionFixture()
        let selected = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B", organization: "org-selected-b")
        await fixture.client.setGrant(selected)
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected?.account.organizationId, "org-selected-b")
        let restarted = NativeConnectionStore(client: fixture.client, vault: fixture.vault, metadata: fixture.metadata, browser: fixture.browser)
        restarted.loadAccounts()
        await restarted.waitForCurrentOperation()
        restarted.reconnect(try XCTUnwrap(restarted.accounts.first))
        await restarted.waitForCurrentOperation()
        XCTAssertEqual(restarted.connected, selected.session)
        let starts = await fixture.client.starts
        XCTAssertEqual(starts.count, 1, "Restart reconnect uses the saved session, not another browser authorization.")
    }

    func testSignOutDeletesOnlyConnectedSessionFromInjectedKeychain() async throws {
        let fixture = try ConnectionFixture()
        let backend = SignOutMemoryKeychain()
        let vault = KeychainNativeCredentialVault(backend: backend)
        let other = try makeGrant(issuer: fixture.issuer, owner: "owner-b", tokenLetter: "B")
        let prior = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "C")
        try await vault.save(other.accessToken, for: other.session.credentialKey)
        try await vault.save(prior.accessToken, for: prior.session.credentialKey)
        let store = NativeConnectionStore(client: fixture.client, vault: vault, metadata: fixture.metadata, browser: fixture.browser)
        store.connect(to: fixture.issuer.rawValue)
        await store.waitForCurrentOperation()
        store.signOut()
        await store.waitForCurrentOperation()
        let removed = try await vault.load(for: fixture.grant.session.credentialKey)
        let otherToken = try await vault.load(for: other.session.credentialKey)
        let priorToken = try await vault.load(for: prior.session.credentialKey)
        XCTAssertNil(removed)
        XCTAssertEqual(otherToken, other.accessToken)
        XCTAssertEqual(priorToken, prior.accessToken)
        XCTAssertEqual(backend.removalCount, 1)
        XCTAssertFalse(store.hasError)
    }

    func testSuccessfulSignInPersistsOnlyVerifiedSessionAndLogoutClearsIt() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected, fixture.grant.session)
        let stored = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        XCTAssertEqual(stored, fixture.grant.accessToken)
        XCTAssertEqual(fixture.store.accounts.count, 1)
        fixture.store.signOut()
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        let removed = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        XCTAssertNil(removed)
        let revoked = await fixture.client.revoked
        XCTAssertEqual(revoked.count, 1)
        XCTAssertTrue(fixture.store.accounts.isEmpty)
    }

    func testOfflineLogoutIsLocalAndDoesNotClaimRemoteRevocation() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        await fixture.client.failRevocation()
        fixture.store.signOut()
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        let credential = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        XCTAssertNil(credential)
        XCTAssertTrue(fixture.store.notice?.contains("not confirmed") == true)
    }

    func testMetadataFailureAfterCommitRestoresPreviousSessionWithoutDeletingItsCredential() async throws {
        let fixture = try ConnectionFixture()
        let prior = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B")
        try await fixture.metadata.upsert(NativeStoredAccount(session: prior.session))
        try await fixture.vault.save(prior.accessToken, for: prior.session.credentialKey)
        await fixture.metadata.failNextCommit()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertTrue(fixture.store.hasError)
        let oldToken = try await fixture.vault.load(for: prior.session.credentialKey)
        let provisionalToken = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        let saved = try await fixture.metadata.load()
        XCTAssertEqual(oldToken, prior.accessToken)
        XCTAssertNil(provisionalToken)
        XCTAssertEqual(saved, [NativeStoredAccount(session: prior.session)])
        XCTAssertEqual(fixture.store.accounts, saved, "Rollback must also refresh the visible saved-account list.")
        let revoked = await fixture.client.revoked
        XCTAssertEqual(revoked, [fixture.grant.accessToken])
    }

    func testSuccessfulSameAccountReplacementRetiresOnlyPriorCredential() async throws {
        let fixture = try ConnectionFixture()
        let prior = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B")
        try await fixture.metadata.upsert(NativeStoredAccount(session: prior.session))
        try await fixture.vault.save(prior.accessToken, for: prior.session.credentialKey)
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected, fixture.grant.session)
        let oldToken = try await fixture.vault.load(for: prior.session.credentialKey)
        let newToken = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        let revoked = await fixture.client.revoked
        XCTAssertNil(oldToken)
        XCTAssertEqual(newToken, fixture.grant.accessToken)
        XCTAssertEqual(revoked, [prior.accessToken])
        XCTAssertFalse(fixture.store.hasError)
    }

    func testPriorRevocationFailureKeepsCommittedReplacementAndWarns() async throws {
        let fixture = try ConnectionFixture()
        let prior = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B")
        try await fixture.metadata.upsert(NativeStoredAccount(session: prior.session))
        try await fixture.vault.save(prior.accessToken, for: prior.session.credentialKey)
        await fixture.client.failRevocation()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected, fixture.grant.session)
        XCTAssertEqual(fixture.store.accounts, [NativeStoredAccount(session: fixture.grant.session)])
        XCTAssertTrue(fixture.store.notice?.contains("cleanup of its previous session") == true)
        let newToken = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        XCTAssertEqual(newToken, fixture.grant.accessToken)
    }

    func testCancelDuringCommitSerializesNewLoginAndRestoresPreviousRecord() async throws {
        let fixture = try ConnectionFixture()
        let prior = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B")
        try await fixture.metadata.upsert(NativeStoredAccount(session: prior.session))
        try await fixture.vault.save(prior.accessToken, for: prior.session.credentialKey)
        await fixture.metadata.pauseNextCommit()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await eventually { await fixture.metadata.commitIsPaused }
        fixture.store.cancelSignIn()
        fixture.store.connect(to: "https://other.example")
        XCTAssertTrue(fixture.store.isBusy)
        await fixture.metadata.releaseCommit()
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        let attempts = await fixture.client.starts.count
        XCTAssertEqual(attempts, 1)
        let saved = try await fixture.metadata.load()
        let oldToken = try await fixture.vault.load(for: prior.session.credentialKey)
        XCTAssertEqual(saved, [NativeStoredAccount(session: prior.session)])
        XCTAssertEqual(oldToken, prior.accessToken)
        XCTAssertFalse(fixture.store.isBusy)
    }

    func testBrowserDeadlineCancelsNeverReturningSessionAndRevokesTransaction() async throws {
        let fixture = try ConnectionFixture(transactionLifetime: 0.03, holdBrowser: true)
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertFalse(fixture.store.isBusy)
        XCTAssertTrue(fixture.store.notice?.contains("timed out") == true)
        XCTAssertEqual(fixture.browser.cancelCount, 1)
        let cancellations = await fixture.client.cancelCount
        XCTAssertEqual(cancellations, 1)
    }

    func testExchangeTransportFailureCancelsBrokerAndNeverStoresCredentials() async throws {
        let fixture = try ConnectionFixture()
        await fixture.client.failExchange()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertTrue(fixture.store.hasError)
        let cancellations = await fixture.client.cancelCount
        let token = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        let saved = try await fixture.metadata.load()
        XCTAssertEqual(cancellations, 1)
        XCTAssertNil(token)
        XCTAssertTrue(saved.isEmpty)
    }

    func testSigningOutSecondAccountPreservesFirstAccountsCredentialAndMetadata() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let second = try makeGrant(issuer: fixture.issuer, owner: "owner-b", tokenLetter: "B")
        await fixture.client.setGrant(second)
        fixture.store.connect(to: fixture.issuer.rawValue, choosingDifferentAccount: true)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.accounts.count, 2)
        XCTAssertEqual(fixture.store.connected, second.session)
        fixture.store.signOut()
        await fixture.store.waitForCurrentOperation()
        let prior = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        let removed = try await fixture.vault.load(for: second.session.credentialKey)
        XCTAssertEqual(prior, fixture.grant.accessToken)
        XCTAssertNil(removed)
        XCTAssertEqual(fixture.store.accounts, [NativeStoredAccount(session: fixture.grant.session)])
        await fixture.client.setReturnedSession(fixture.grant.session)
        fixture.store.reconnect(NativeStoredAccount(session: fixture.grant.session))
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(fixture.store.connected, fixture.grant.session)
    }

    func testForeignSessionCannotAttachToSavedAccount() async throws {
        let fixture = try ConnectionFixture()
        let foreign = try makeGrant(issuer: fixture.issuer, owner: "owner-b", tokenLetter: "C")
        try await fixture.vault.save(foreign.accessToken, for: fixture.grant.session.credentialKey)
        await fixture.client.setReturnedSession(foreign.session)
        fixture.store.reconnect(NativeStoredAccount(session: fixture.grant.session))
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertTrue(fixture.store.hasError)
        let revoked = await fixture.client.revoked
        XCTAssertTrue(revoked.isEmpty, "A mismatched token must not be used to mutate another session.")
    }

    func testAnotherProcessesReplacementWinsOverStaleSignInPublication() async throws {
        let fixture = try ConnectionFixture()
        let prior = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B")
        let newer = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "C")
        try await fixture.metadata.upsert(NativeStoredAccount(session: prior.session))
        try await fixture.vault.save(newer.accessToken, for: newer.session.credentialKey)
        await fixture.metadata.supersedeOnNextReplacement(with: NativeStoredAccount(session: newer.session))
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertEqual(fixture.store.accounts, [NativeStoredAccount(session: newer.session)])
        let surviving = try await fixture.vault.load(for: newer.session.credentialKey)
        let provisional = try await fixture.vault.load(for: fixture.grant.session.credentialKey)
        let revoked = await fixture.client.revoked
        XCTAssertEqual(surviving, newer.accessToken)
        XCTAssertNil(provisional)
        XCTAssertEqual(revoked, [fixture.grant.accessToken])
    }

    func testAnotherProcessesReplacementCannotBeOverwrittenByStaleReconnect() async throws {
        let fixture = try ConnectionFixture()
        let prior = NativeStoredAccount(session: fixture.grant.session)
        let newer = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "B")
        try await fixture.metadata.upsert(prior)
        try await fixture.vault.save(fixture.grant.accessToken, for: fixture.grant.session.credentialKey)
        await fixture.metadata.supersedeOnNextReplacement(with: NativeStoredAccount(session: newer.session))
        fixture.store.reconnect(prior)
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertEqual(fixture.store.accounts, [NativeStoredAccount(session: newer.session)])
        let revoked = await fixture.client.revoked
        XCTAssertTrue(revoked.isEmpty)
    }

    func testKeychainFailureNeverPublishesConnectedAccount() async throws {
        let fixture = try ConnectionFixture()
        await fixture.vault.failWrites()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertNil(fixture.store.connected)
        XCTAssertTrue(fixture.store.accounts.isEmpty)
        let revoked = await fixture.client.revoked
        XCTAssertEqual(revoked, [fixture.grant.accessToken])
    }

    func testInvalidOriginDoesNotStartNetworkOrClearConnectedSession() async throws {
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: "http://fusion.example")
        let attempts = await fixture.client.starts.count
        XCTAssertEqual(attempts, 0)
        XCTAssertFalse(fixture.store.isBusy)
        XCTAssertTrue(fixture.store.hasError)
        XCTAssertFalse(fixture.store.canReloadSavedAccounts)
    }

    func testSavedAccountRetryIsOnlyOfferedForFailedMetadataLoad() async throws {
        let fixture = try ConnectionFixture()
        await fixture.metadata.failNextLoad()
        fixture.store.loadAccounts()
        await fixture.store.waitForCurrentOperation()
        XCTAssertTrue(fixture.store.canReloadSavedAccounts)
        fixture.store.loadAccounts()
        await fixture.store.waitForCurrentOperation()
        XCTAssertFalse(fixture.store.canReloadSavedAccounts)
        XCTAssertFalse(fixture.store.hasError)
        fixture.store.connect(to: "http://fusion.example")
        XCTAssertFalse(fixture.store.canReloadSavedAccounts)
    }

    private func eventually(_ condition: () async -> Bool) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected asynchronous transition did not occur.")
    }
}

private func makeGrant(issuer: NativeIssuer, owner: String, tokenLetter: String, organization: String? = nil, scope: NativeHostedConsentScope? = nil) throws -> NativeSessionGrant {
    let account = try NativeAccount(ownerId: owner, displayName: "Fixture account", email: "fixture@example.com", organizationId: organization)
    let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
                                   expiresAt: Date().addingTimeInterval(600), capabilities: NativeCapability.allCases, consentScope: scope)
    return try NativeSessionGrant(session: session, accessToken: NativeAccessToken("fna1_" + String(repeating: tokenLetter, count: 43)))
}

private final class ChatSwitchAuthorizationChecks: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func record() -> Int { lock.withLock { count += 1; return count } }
}

private final class ChatSwitchClock: @unchecked Sendable {
    private let lock = NSLock()
    private var offset: TimeInterval = 0
    var now: Date { lock.withLock { Date().addingTimeInterval(offset) } }
    func advance(by value: TimeInterval) { lock.withLock { offset += value } }
}

@MainActor private final class ChatSwitchFixture {
    let connection: ConnectionFixture
    let driver = NativeChatSyncDriver()
    let root: URL
    let library: NativeChatLibraryService
    let storage: NativeChatFolderThreadStorage

    init(now: @escaping @Sendable () -> Date, verifyHosted: Bool = true,
         handshake: any NativeHostedHandshaking = ScopedFeaturesHandshake()) async throws {
        connection = try ConnectionFixture(now: now, handshake: handshake)
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("72s-switch-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let profile = NativeDeviceProfileStore(rootURL: root)
        let owner = try await profile.bootstrap()
        storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        connection.store.connect(to: connection.issuer.rawValue)
        await connection.store.waitForCurrentOperation()
        if verifyHosted {
            connection.store.hostedSession?.checkConnection(checkEvents: false)
            await connection.store.hostedSession?.waitForCurrentOperation()
        }
        activate()
    }

    func enable() { driver.setEnabled(true, connection: connection.store, library: library) }

    func activate(library: NativeChatLibraryService? = nil) {
        let library = library ?? self.library
        driver.activate(driver.input(connection: connection.store, library: library), connection: connection.store, library: library)
    }

    func dispose() {
        try? FileManager.default.trashItem(at: root, resultingItemURL: nil)
    }
}

private actor WorksAloneTransport: NativeHTTPTransport {
    private(set) var hosts: [String] = []
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        hosts.append(request.url?.host ?? "<no host>")
        throw NativeIdentityError.transportUnavailable
    }
}

@MainActor
private final class ConnectionFixture {
    let issuer: NativeIssuer
    let grant: NativeSessionGrant
    let client: ConnectionClient
    let vault = ConnectionVault()
    let metadata = ConnectionMetadata()
    let browser: ConnectionBrowser
    let store: NativeConnectionStore

    init(transactionLifetime: TimeInterval = 300, holdBrowser: Bool = false,
         now: @escaping @Sendable () -> Date = { .now },
         handshake: any NativeHostedHandshaking = ScopedFeaturesHandshake(),
         installationID: any NativeInstallationIDProviding = TestInstallationID(value: nil)) throws {
        issuer = try NativeIssuer("https://fusion.example")
        grant = try makeGrant(issuer: issuer, owner: "owner-a", tokenLetter: "A")
        client = ConnectionClient(grant: grant, transactionLifetime: transactionLifetime)
        browser = ConnectionBrowser(client: client, hold: holdBrowser)
        store = NativeConnectionStore(client: client, handshakeClient: handshake, vault: vault, metadata: metadata,
                                      browser: browser, installationID: installationID, now: now)
    }
}

private struct TestInstallationID: NativeInstallationIDProviding {
    let value: UUID?
    func identifier() async -> UUID? { value }
}

private struct UnauthorizedHostedHandshake: NativeHostedHandshaking {
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        throw NativeHostedError.unauthorized
    }
}

private struct ScopedFeaturesHandshake: NativeHostedHandshaking {
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        NativeHostedHandshake(serverVersion: "0.19.13", protocolVersion: 1, minClientProtocol: 1, maxClientProtocol: 1,
                              capabilities: [NativeSession.shareCapability, NativeSession.vaultSyncCapability, NativeSession.chatSyncCapability])
    }
}

private actor PausedChatSwitchHandshake: NativeHostedHandshaking {
    private var waiting: CheckedContinuation<Void, Never>?
    private var resumed = false
    private let succeeds: Bool

    init(succeeds: Bool = false) { self.succeeds = succeeds }

    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        if !resumed { await withCheckedContinuation { waiting = $0 } }
        guard succeeds else { throw NativeHostedError.unavailable }
        return try await ScopedFeaturesHandshake().handshake(issuer: issuer, accessToken: accessToken)
    }

    func resume() {
        resumed = true
        waiting?.resume()
        waiting = nil
    }
}

private actor ConnectionClient: NativeAuthClient {
    var grant: NativeSessionGrant
    var transactionLifetime: TimeInterval
    func setTransactionLifetime(_ value: TimeInterval) { transactionLifetime = value }
    var starts: [NativeAuthAttempt] = []
    var revoked: [NativeAccessToken] = []
    var cancelCount = 0
    var lastStart: NativeAuthStart?
    var returnedSession: NativeSession
    var revocationFailure: (any Error)?
    var exchangeFailure: (any Error)?
    var capabilitiesFail = false
    private var deviceLinkAdvertised = false
    private var installationIDAdvertised = false
    private var sessionEnded = false
    var cancellationFailure: (any Error)?
    var startFailure: (any Error)?
    init(grant: NativeSessionGrant, transactionLifetime: TimeInterval) {
        self.grant = grant; self.transactionLifetime = transactionLifetime; returnedSession = grant.session
    }
    func start(_ attempt: NativeAuthAttempt) async throws -> NativeAuthStart {
        if let startFailure { throw startFailure }
        starts.append(attempt)
        let id = UUID()
        let value = try NativeAuthStart(issuer: attempt.issuer, transactionId: id,
                                       authorizationURL: attempt.issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString),
                                       expiresAt: Date().addingTimeInterval(transactionLifetime))
        lastStart = value
        return value
    }
    func exchange(start: NativeAuthStart, code: String, attempt: NativeAuthAttempt) async throws -> NativeSessionGrant {
        if let exchangeFailure { throw exchangeFailure }
        return grant
    }
    func session(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeSession {
        if sessionEnded { throw NativeIdentityError.signedOut }
        return returnedSession
    }
    func cancel(start: NativeAuthStart, attempt: NativeAuthAttempt) async throws {
        cancelCount += 1
        if let cancellationFailure { throw cancellationFailure }
    }
    func revoke(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws {
        if let revocationFailure { throw revocationFailure }
        revoked.append(accessToken)
    }
    func capabilities(issuer: NativeIssuer) async throws -> NativeCapabilityDescriptor {
        if capabilitiesFail { throw NativeIdentityError.nativeSignInUnsupported }
        return NativeCapabilityDescriptor(issuer: issuer, capabilities: NativeCapability.allCases,
                                          advertisesDeviceLink: deviceLinkAdvertised,
                                          advertisesInstallationID: installationIDAdvertised)
    }
    func advertiseDeviceLink() { deviceLinkAdvertised = true }
    func advertiseInstallationID() { installationIDAdvertised = true }
    func endSession() { sessionEnded = true }
    func failCapabilities() { capabilitiesFail = true }
    func failStart(_ error: any Error) { startFailure = error }
    func failCancellation(_ error: any Error = NativeIdentityError.transportUnavailable) { cancellationFailure = error }
    func failRevocation(_ error: any Error = NativeIdentityError.transportUnavailable) { revocationFailure = error }
    func failExchange(_ error: any Error = NativeIdentityError.transportUnavailable) { exchangeFailure = error }
    func setGrant(_ grant: NativeSessionGrant) { self.grant = grant; returnedSession = grant.session }
    func setReturnedSession(_ session: NativeSession) { returnedSession = session }
    func callback() throws -> URL {
        guard let start = lastStart, let attempt = starts.last else { throw NativeIdentityError.invalidCallback }
        var parts = URLComponents(string: NativeAuthCallback.redirectURI)!
        parts.queryItems = [URLQueryItem(name: "transactionId", value: start.transactionId.uuidString),
                            URLQueryItem(name: "state", value: attempt.state),
                            URLQueryItem(name: "issuer", value: attempt.issuer.rawValue),
                            URLQueryItem(name: "code", value: String(repeating: "d", count: 43))]
        return parts.url!
    }
}

private final class SignOutMemoryKeychain: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var removals = 0
    var removalCount: Int { lock.lock(); defer { lock.unlock() }; return removals }
    func write(_ data: Data, account: String) { lock.lock(); defer { lock.unlock() }; values[account] = data }
    func read(account: String) -> Data? { lock.lock(); defer { lock.unlock() }; return values[account] }
    func remove(account: String) { lock.lock(); defer { lock.unlock() }; removals += 1; values[account] = nil }
}

@MainActor private final class ConnectionBrowser: NativeBrowserAuthenticating {
    let client: ConnectionClient
    var hold: Bool
    var cancelCount = 0
    var failure: (any Error)?
    var pending: CheckedContinuation<URL, Error>?
    init(client: ConnectionClient, hold: Bool) { self.client = client; self.hold = hold }
    func authenticate(at url: URL, callbackScheme: String) async throws -> URL {
        if let failure { throw failure }
        if hold { return try await withCheckedThrowingContinuation { pending = $0 } }
        return try await client.callback()
    }
    func cancel() { cancelCount += 1; let previous = pending; pending = nil; previous?.resume(throwing: CancellationError()) }
}

private actor ConnectionVault: NativeCredentialVault {
    var values: [NativeCredentialKey: NativeAccessToken] = [:]
    var writeFailure: (any Error)?
    var removeFailure: (any Error)?
    var saveCount = 0
    func save(_ token: NativeAccessToken, for key: NativeCredentialKey) async throws {
        saveCount += 1
        if let writeFailure { throw writeFailure }; values[key] = token
    }
    func load(for key: NativeCredentialKey) async throws -> NativeAccessToken? { values[key] }
    func remove(for key: NativeCredentialKey) async throws { if let removeFailure { throw removeFailure }; values[key] = nil }
    func failWrites(_ error: any Error = NativeIdentityError.keychainUnavailable) { writeFailure = error }
    func failRemoval(_ error: any Error) { removeFailure = error }
}

private actor ConnectionMetadata: NativeAccountMetadataStorage {
    var records: [NativeStoredAccount] = []
    var failsAfterCommit = false
    var pauseCommit = false
    var commitIsPaused = false
    var pending: CheckedContinuation<Void, Never>?
    var loadFails = false
    var nextReplacement: NativeStoredAccount?
    func load() async throws -> [NativeStoredAccount] {
        if loadFails { loadFails = false; throw NativeIdentityError.metadataUnavailable }
        return records
    }
    func upsert(_ account: NativeStoredAccount) async throws {
        records.removeAll { $0.key == account.key }; records.append(account)
        if pauseCommit {
            pauseCommit = false
            commitIsPaused = true
            await withCheckedContinuation { pending = $0 }
        }
        if failsAfterCommit { failsAfterCommit = false; throw NativeIdentityError.metadataUnavailable }
    }
    func replace(_ account: NativeStoredAccount, expecting prior: NativeStoredAccount?) async throws -> Bool {
        if let incoming = nextReplacement {
            records.removeAll { $0.key == incoming.key }
            records.append(incoming)
            nextReplacement = nil
        }
        guard records.first(where: { $0.key == account.key }) == prior else { return false }
        try await upsert(account)
        return true
    }
    func remove(key: NativeAccountKey, matchingSessionId: UUID) async throws {
        records.removeAll { $0.key == key && $0.session.sessionId == matchingSessionId }
    }
    func restore(_ prior: NativeStoredAccount?, replacing account: NativeStoredAccount) async throws {
        guard records.contains(where: { $0.key == account.key && $0.session.sessionId == account.session.sessionId }) else { return }
        records.removeAll { $0.key == account.key }
        if let prior { records.append(prior) }
    }
    func failNextCommit() { failsAfterCommit = true }
    func failNextLoad() { loadFails = true }
    func supersedeOnNextReplacement(with account: NativeStoredAccount) { nextReplacement = account }
    func pauseNextCommit() { pauseCommit = true }
    func releaseCommit() { let previous = pending; pending = nil; commitIsPaused = false; previous?.resume() }
}

@MainActor final class NativeAccountConnectionCopyTests: XCTestCase {
    func testAccountConnectionNoticeInSettings() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let fixture = try ConnectionFixture()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        XCTAssertNotNil(fixture.store.connected)
        XCTAssertEqual(fixture.store.notice, "Account connected.")

        let capture = try captureFolder()
        let appearances: [NSAppearance.Name] = capture == nil ? [.aqua] : [.aqua, .darkAqua]
        for appearance in appearances {
            let size = NSRect(x: 100, y: 100, width: 800, height: 620)
            let window = NSWindow(contentRect: size, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Fusion QA · Account connection \(UUID())"
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: NativeAccountSettingsView()
                .environment(fixture.store)
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
                .environment(\.appearsActive, true))
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }

            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            do {
                let connected = try XCTUnwrap(sidebarCleanupFindAX(windowTitle: window.title, label: "Account connected."))
                let obsolete = try sidebarCleanupFindAX(windowTitle: window.title,
                                                        label: "Account access only · execution unavailable")
                XCTAssertNil(obsolete)
                let position = try sidebarCleanupAXPosition(connected)
                let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
                let local = CGPoint(x: position.x, y: screenTop - position.y)
                XCTAssertTrue(window.convertToScreen(window.contentLayoutRect).contains(local))
            } catch SidebarCleanupAXError.unavailable(let status) {
                try hostedAppKitSkipIfAXUnavailable(status, test: self, operation: "Read the Account connection notice")
                throw SidebarCleanupAXError.unavailable(status)
            }
            if let capture {
                let theme = appearance == .darkAqua ? "dark" : "light"
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: capture.appendingPathComponent("account-\(theme).png"), options: .withoutOverwriting)
            }
        }
    }

    private func captureFolder() throws -> URL? {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["FUSION_78C2_ACCOUNT_CAPTURES"] else { return nil }
        let shared = try XCTUnwrap(environment["FUSION_BUILD_SHARED"])
        let parent = URL(fileURLWithPath: shared, isDirectory: true).appendingPathComponent("78c2")
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        let prefix = "account-captures-"
        let name = folder.lastPathComponent
        return try XCTUnwrap(folder.deletingLastPathComponent().path == parent.path &&
                             folder.resolvingSymlinksInPath().path == folder.path &&
                             name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
                             ? folder : nil, "Use an isolated 78C2 Account capture folder on the SSD")
    }
}

@MainActor final class NativeChatSyncAccountViewTests: XCTestCase {
    func testRemovedChatsAreCollapsedAndCountedAndHiddenWhenEmpty() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())

        let captureRoot = try syncCaptureRoot()
        let fixture = try await ChatSwitchFixture(now: { .now }, verifyHosted: false)
        defer { fixture.dispose() }
        let connection = fixture.connection.store
        let account = try XCTUnwrap(connection.connected)
        let binding = NativeChatSyncCoordinator.Binding(key: account.key, profile: fixture.library.ownerID)
        let coordinator = NativeChatSyncCoordinator(storage: fixture.storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        let now = Int64(Date.now.timeIntervalSince1970 * 1_000)
        var removed: [NativeChatSyncTombstone] = []
        for index in 1...2 {
            let id = UUID()
            let snapshot = NativeChatSyncSnapshot(chat: .init(chatId: id, revision: 1,
                title: "Removed chat fixture \(index)", createdAt: 1_000, updatedAt: 2_000,
                pinned: false, archived: false), messages: [
                    .init(chatId: id, messageId: UUID(), createdAt: 2_000, role: .user, text: "Synthetic chat")
                ])
            _ = try await fixture.storage.mergeSyncSnapshot(snapshot, expectedLocalRevision: nil)
            let saved = try await fixture.storage.syncSnapshot(threadID: id)
            removed.append(try await fixture.storage.syncTrash(threadID: id, expectedRevision: saved.chat.revision,
                deletedAt: now - Int64(index) * 86_400_000))
        }
        let notice = "1 chat could not sync: Quarterly planning. It was kept on this Mac."
        if captureRoot != nil {
            // Feed a synthetic saved sync result to the actual Settings driver.
            let journal = fixture.root.appendingPathComponent("chat-sync-v1.json")
            var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
            let skipped = try JSONEncoder().encode([UUID(): "Quarterly planning"])
            saved["skipped"] = try JSONSerialization.jsonObject(with: skipped)
            try JSONSerialization.data(withJSONObject: saved).write(to: journal, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        }
        func refreshStatus() {
            fixture.driver.activate(fixture.driver.input(connection: connection, library: fixture.library),
                                    connection: connection, library: fixture.library, restart: true)
        }
        refreshStatus()
        try await waitUntil { fixture.driver.trashed.count == 2 }
        if captureRoot != nil { XCTAssertEqual(fixture.driver.notice, notice) }

        let appearances: [NSAppearance.Name] = captureRoot == nil ? [.aqua] : [.aqua, .darkAqua]
        for appearance in appearances {
            for expanded in [false, true] {
                var section = NativeAccountSyncSection(connection: connection, chatSync: fixture.driver,
                                                       vaultSync: nil, library: fixture.library)
                if expanded { section.initiallyShowsRemovedChats = true }
                let host = NSHostingView(rootView: Form { section }
                    .formStyle(.grouped)
                    .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
                    .environment(\.appearsActive, true))
                let size = NSRect(x: 100, y: 100, width: 680, height: expanded ? 390 : 330)
                let window = NSWindow(contentRect: size, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.title = "Fusion QA · Removed chats \(UUID())"
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                defer { window.orderOut(nil); window.close() }

                func find(_ label: String?, role: String? = nil) throws -> AXUIElement? {
                    host.layoutSubtreeIfNeeded()
                    _ = window.accessibilityChildren()
                    do {
                        return try sidebarCleanupFindAX(windowTitle: window.title, label: label, role: role)
                    } catch SidebarCleanupAXError.unavailable(let status) {
                        try hostedAppKitSkipIfAXUnavailable(status, test: self, operation: "Read removed chats in Settings")
                        throw SidebarCleanupAXError.unavailable(status)
                    }
                }
                func waitFor(_ label: String) async throws {
                    let deadline = ContinuousClock.now + .seconds(5)
                    repeat {
                        if try find(label) != nil { return }
                        try await Task.sleep(for: .milliseconds(25))
                    } while ContinuousClock.now < deadline
                    _ = try XCTUnwrap(nil as AXUIElement?, "Settings did not expose \(label)")
                }

                try await waitFor("Sync chats with Cloud")
                try await waitFor("Removed chats (2)")
                _ = try XCTUnwrap(find(nil, role: kAXDisclosureTriangleRole))
                if expanded {
                    try await waitFor("Undo delete")
                    let undo = try sidebarCleanupMatchingAX(windowTitle: window.title, label: "Undo delete", role: kAXButtonRole)
                    XCTAssertEqual(undo.count, 2)
                } else {
                    XCTAssertNil(try find("Undo delete", role: kAXButtonRole), "Removed chats start collapsed")
                }
                if let captureRoot {
                    try await waitFor(notice)
                    let theme = appearance == .darkAqua ? "dark" : "light"
                    let state = expanded ? "opened" : "collapsed"
                    try await captureSyncSection(host, to: captureRoot.appendingPathComponent("sync-\(theme)-\(state).png"))
                }

                if expanded, appearance == appearances.last {
                    for item in removed {
                        try await fixture.storage.syncRestore(threadID: item.chatId, expectedTombstoneRevision: item.revision)
                    }
                    refreshStatus()
                    try await waitUntil { fixture.driver.trashed.isEmpty }
                    let deadline = ContinuousClock.now + .seconds(5)
                    while try find(nil, role: kAXDisclosureTriangleRole) != nil, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    XCTAssertNil(try find(nil, role: kAXDisclosureTriangleRole))
                    XCTAssertNil(try find("Removed chats (0)"))
                    XCTAssertNil(try find("Undo delete"))
                }
            }
        }
    }

    private func syncCaptureRoot() throws -> URL? {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["FUSION_78C_SYNC_CAPTURES"] else { return nil }
        let shared = try XCTUnwrap(environment["FUSION_BUILD_SHARED"])
        let parent = URL(fileURLWithPath: shared, isDirectory: true)
            .appendingPathComponent("78c").resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let prefix = "sync-captures-"
        let name = root.lastPathComponent
        let capture = try XCTUnwrap(root.deletingLastPathComponent().path == parent.path &&
                                    root.resolvingSymlinksInPath().path == root.path &&
                                    name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
                                    ? root : nil,
                                    "Use a fresh sync-captures-UUID folder in the SSD 78c build space")
        return try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: capture.path).isEmpty ? capture : nil,
                             "The capture folder must be empty")
    }

    private func captureSyncSection(_ host: NSView, to url: URL) async throws {
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: url, options: .withoutOverwriting)
    }

    func testAccountSwitchExposesApprovalAndRefusalNotices() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())

        let clock = ChatSwitchClock()
        let expired = try await ChatSwitchFixture(now: { clock.now })
        defer { expired.dispose() }
        clock.advance(by: 601)
        expired.enable()
        try await capture("expired", .init(expired), switchEnabled: true, signInAgain: true)

        let fixture = try await ChatSwitchFixture(now: { .now })
        defer { fixture.dispose() }
        let store = fixture.connection.store
        let differentCredential = try makeGrant(issuer: fixture.connection.issuer, owner: "owner-a", tokenLetter: "M")
        let mismatch = NativeConnectionStore.chatSyncReadiness(
            session: differentCredential.session, hosted: store.hostedSession, busy: false, now: .now)
        XCTAssertEqual(mismatch, .sessionChanged)
        fixture.driver.showEnableReadiness(mismatch)
        try await capture("credential-mismatch", .init(fixture), switchEnabled: true)

        fixture.connection.browser.hold = true
        store.authorizeVaultSync()
        try await waitForBrowser(fixture)
        fixture.enable()
        try await capture("busy", .init(fixture), switchEnabled: false)
        store.cancelSignIn()
        await store.waitForCurrentOperation()

        fixture.enable()
        try await waitForBrowser(fixture)
        try await capture("waiting", .init(fixture), switchEnabled: false)
        store.cancelSignIn()
        await store.waitForCurrentOperation()
        try await capture("cancelled", .init(fixture), switchEnabled: true)

        await fixture.connection.client.setTransactionLifetime(0.2)
        fixture.enable()
        await store.waitForCurrentOperation()
        try await capture("timed-out", .init(fixture), switchEnabled: true)

        await fixture.connection.client.setTransactionLifetime(300)
        fixture.connection.browser.hold = false
        await fixture.connection.client.setGrant(differentCredential)
        fixture.enable()
        await store.waitForCurrentOperation()
        try await capture("missing-scope", .init(fixture), switchEnabled: true)

        let other = try await ChatSwitchFixture(now: { .now })
        defer { other.dispose() }
        fixture.connection.browser.hold = true
        fixture.enable()
        try await waitForBrowser(fixture)
        fixture.activate(library: other.library)
        store.cancelSignIn()
        await store.waitForCurrentOperation()
        try await capture("selection-changed", .init(fixture, library: other.library), switchEnabled: true)
    }

    func testLegacyStorageAndHandshakeNoticesThroughAccountView() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())

        let unexpected = try await ChatSwitchFixture(now: { .now })
        defer { unexpected.dispose() }
        let chats = unexpected.root.appendingPathComponent("chats-v2")
        let file = chats.appendingPathComponent(".DS_Store")
        try Data("Opaque synthetic fixture".utf8).write(to: file)
        try NativeChatSyncLegacyFixture.write(in: unexpected.root, owner: unexpected.library.ownerID)
        try await approve(unexpected)
        XCTAssertEqual(unexpected.driver.notice, "Chat sync stopped. The local chat folder has an unexpected item (.DS_Store). Local chats were kept.")
        try await capture("unexpected-item", .init(unexpected), switchEnabled: true)

        let hidden = chats.appendingPathComponent("fixture-private-identifier")
        try FileManager.default.moveItem(at: file, to: hidden)
        unexpected.enable()
        try await waitUntil { !unexpected.driver.isEnabling }
        XCTAssertEqual(unexpected.driver.notice, "Chat sync stopped. The local chat folder has an unexpected item. Local chats were kept.")
        try await capture("withheld-item-name", .init(unexpected), switchEnabled: true)

        let unsafe = try await ChatSwitchFixture(now: { .now })
        defer { unsafe.dispose() }
        let unsafeChats = unsafe.root.appendingPathComponent("chats-v2")
        try FileManager.default.createSymbolicLink(at: unsafeChats.appendingPathComponent(NativeChatSyncLegacyFixture.name),
                                                   withDestinationURL: unsafeChats.appendingPathComponent(".owner.json"))
        try await approve(unsafe)
        XCTAssertEqual(unsafe.driver.notice, "Chat sync stopped. The local chat folder has unsafe ownership, permissions, or links. Local chats were kept.")
        try await capture("unsafe-storage", .init(unsafe), switchEnabled: true)

        let corrupt = try await ChatSwitchFixture(now: { .now })
        defer { corrupt.dispose() }
        let journal = corrupt.root.appendingPathComponent("chat-sync-v1.json")
        try Data("{".utf8).write(to: journal)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
        corrupt.driver.activate(corrupt.driver.input(connection: corrupt.connection.store, library: corrupt.library),
                                connection: corrupt.connection.store, library: corrupt.library, restart: true)
        try await waitUntil { corrupt.driver.notice != nil }
        XCTAssertEqual(corrupt.driver.notice, "Chat sync stopped. Local sync metadata is unreadable. Local chats were kept.")
        try await capture("unreadable-metadata", .init(corrupt), switchEnabled: true)

        let gate = PausedChatSwitchHandshake()
        let checking = try await ChatSwitchFixture(now: { .now }, verifyHosted: false, handshake: gate)
        defer { checking.dispose() }
        checking.enable()
        do {
            XCTAssertEqual(checking.driver.notice, "Checking the Cloud connection for chat sync…")
            try await capture("checking-hosted", .init(checking), switchEnabled: false)
        } catch {
            await gate.resume()
            throw error
        }
        await gate.resume()
        try await waitUntil { !checking.driver.isEnabling }
        XCTAssertEqual(checking.driver.notice, "The Cloud connection could not be verified for chat sync. Check the connection and try again.")
        try await capture("hosted-check-failed", .init(checking), switchEnabled: true)
    }

    private func approve(_ fixture: ChatSwitchFixture) async throws {
        let scoped = try makeGrant(issuer: fixture.connection.issuer, owner: "owner-a", tokenLetter: "B", scope: .chatSync)
        await fixture.connection.client.setGrant(scoped)
        fixture.enable()
        await fixture.connection.store.waitForCurrentOperation()
        try await waitUntil { !fixture.driver.isEnabling }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    private func waitForBrowser(_ fixture: ChatSwitchFixture) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while fixture.connection.browser.pending == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try XCTUnwrap(fixture.connection.browser.pending)
    }

    @MainActor private struct Presentation {
        let fixture: ChatSwitchFixture
        let library: NativeChatLibraryService
        init(_ fixture: ChatSwitchFixture, library: NativeChatLibraryService? = nil) {
            self.fixture = fixture
            self.library = library ?? fixture.library
        }
    }

    private func capture(_ name: String, _ sample: Presentation, switchEnabled: Bool, signInAgain: Bool = false) async throws {
        let driver = sample.fixture.driver
        let expected = name == "busy"
            ? "An account operation is in progress. Try again when it finishes."
            : try XCTUnwrap(driver.notice)
        let title = "Fusion QA · Sync · \(name)"
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 620, height: 210),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        let host = NSHostingView(rootView: Form {
            Section("Sync") {
                NativeChatSyncAccountControl(connection: sample.fixture.connection.store, driver: driver, library: sample.library)
            }
        }.formStyle(.grouped))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        let deadline = ContinuousClock.now + .seconds(5)
        var notice: AXUIElement?
        var toggle: AXUIElement?
        repeat {
            host.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            notice = try sidebarCleanupFindAX(windowTitle: title, label: expected)
            let controls = try sidebarCleanupMatchingAX(windowTitle: title, label: nil).filter { element in
                var role: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
                      let name = role as? String else { return false }
                return name == "AXSwitch" || name == kAXCheckBoxRole
            }
            XCTAssertLessThanOrEqual(controls.count, 1)
            toggle = controls.first
            if notice != nil, toggle != nil { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        let toggleElement = try XCTUnwrap(toggle)
        _ = try XCTUnwrap(notice)
        var enabled: CFTypeRef?
        var value: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(toggleElement, kAXEnabledAttribute as CFString, &enabled), .success)
        XCTAssertEqual(enabled as? Bool, switchEnabled)
        XCTAssertEqual(AXUIElementCopyAttributeValue(toggleElement, kAXValueAttribute as CFString, &value), .success)
        let axValue = (value as? String) ?? (value as? NSNumber)?.stringValue
        XCTAssertTrue(axValue == "off" || axValue == "0", "Expected an off switch, got \(String(describing: axValue)).")
        let action = try sidebarCleanupFindAX(windowTitle: title, label: "Sign in again", role: kAXButtonRole)
        XCTAssertEqual(action != nil, signInAgain)

        let environment = ProcessInfo.processInfo.environment
        guard let evidence = environment["FUSION_72T_QA_EVIDENCE"] ?? environment["FUSION_72S_QA_EVIDENCE"] else { return }
        let root = URL(fileURLWithPath: evidence, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let contents = "Sync chats with Cloud · value=\(axValue ?? "unavailable") · enabled=\(enabled as? Bool ?? false)\n\(expected)\n" +
                       (signInAgain ? "Button · Sign in again\n" : "")
        try contents.write(to: root.appendingPathComponent(name + "-AX.txt"), atomically: true, encoding: .utf8)

        let original = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: original)
        let pixelsWide = max(1, original.pixelsWide / 10)
        let pixelsHigh = max(1, original.pixelsHigh / 10)
        let frame = NSRect(x: 0, y: 0, width: pixelsWide, height: pixelsHigh)
        let thumbnail = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let graphics = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: thumbnail))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        original.draw(in: frame)
        NSGraphicsContext.restoreGraphicsState()
        let png = try XCTUnwrap(thumbnail.representation(using: .png, properties: [:]))
        try png.write(to: root.appendingPathComponent(name + "-scale-0.1.png"), options: .atomic)
    }
}

@MainActor
extension NativeConnectionStoreTests {
    func testLinkPermissionWaitHasNoConnectionDeadlineAndApprovalContinuesToOffer() async throws {
        let (fixture, host, timing) = try await linkPermissionFixture()
        defer { host.disconnectFixture() }
        fixture.browser.hold = true
        let approved = try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "L", scope: .deviceLink)
        await fixture.client.setGrant(approved)
        host.beginPairing()
        await eventually { fixture.browser.pending != nil }
        XCTAssertTrue(host.isRequestingPairingConsent)
        XCTAssertEqual(host.pairingState, .preparing)
        XCTAssertEqual(timing.preparationDeadlines, 0, "Browser approval must never consume the 15 second connection deadline")
        let callback = try await fixture.client.callback()
        let pending = fixture.browser.pending
        fixture.browser.pending = nil
        pending?.resume(returning: callback)
        await fixture.store.waitForCurrentOperation()
        await eventually { host.pairing?.code != nil }
        XCTAssertFalse(host.isRequestingPairingConsent)
        XCTAssertEqual(timing.preparationDeadlines, 1)
    }

    func testLinkPermissionMissingScopeIsRetryableAndCancelledPairingIgnoresLateApproval() async throws {
        let (fixture, host, timing) = try await linkPermissionFixture()
        defer { host.disconnectFixture() }
        host.beginPairing()
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(host.pairingState, .failed(.permissionRequired))
        XCTAssertEqual(timing.preparationDeadlines, 0)
        fixture.browser.hold = true
        await fixture.client.setGrant(try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "L", scope: .deviceLink))
        host.restartPairing()
        await eventually { fixture.browser.pending != nil }
        host.cancelPairing()
        let callback = try await fixture.client.callback()
        let pending = fixture.browser.pending
        fixture.browser.pending = nil
        pending?.resume(returning: callback)
        await fixture.store.waitForCurrentOperation()
        XCTAssertEqual(host.pairingState, .idle)
        XCTAssertFalse(host.isRequestingPairingConsent)
        XCTAssertEqual(timing.preparationDeadlines, 0)
    }

    func testLinkPermissionProfileSwitchFencesLateApproval() async throws {
        let (fixture, host, timing) = try await linkPermissionFixture()
        defer { host.disconnectFixture() }
        fixture.browser.hold = true
        await fixture.client.setGrant(try makeGrant(issuer: fixture.issuer, owner: "owner-a", tokenLetter: "L", scope: .deviceLink))
        host.beginPairing()
        await eventually { fixture.browser.pending != nil }
        host.bind(connection: fixture.store, profileID: LocalProfileID(UUID()), projects: { [] },
                  start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        let callback = try await fixture.client.callback()
        let pending = fixture.browser.pending
        fixture.browser.pending = nil
        pending?.resume(returning: callback)
        await fixture.store.waitForCurrentOperation()
        XCTAssertFalse(host.isRequestingPairingConsent)
        XCTAssertFalse(host.isEnabled)
        XCTAssertEqual(timing.preparationDeadlines, 0)
    }

    private func linkPermissionFixture() async throws -> (ConnectionFixture, NativeDeviceLinkHost, LinkPermissionTiming) {
        let fixture = try ConnectionFixture(handshake: LinkPermissionHandshake())
        await fixture.client.advertiseDeviceLink()
        fixture.store.connect(to: fixture.issuer.rawValue)
        await fixture.store.waitForCurrentOperation()
        let hosted = try XCTUnwrap(fixture.store.hostedSession)
        hosted.checkConnection(checkEvents: false)
        await hosted.waitForCurrentOperation()
        let owner = LocalProfileID(UUID())
        let vault = LinkPermissionStorage()
        struct Seed: Encodable {
            let identity = NativeDeviceLinkPairing.newIdentity()
            let owner: LocalProfileID
            let enabled = true
            let enabledAccount: NativeAccountKey
        }
        try vault.save(JSONEncoder().encode(Seed(owner: owner, enabledAccount: fixture.grant.session.key)))
        let timing = LinkPermissionTiming()
        let host = NativeDeviceLinkHost(storage: vault, sleep: { duration in
            if duration == .seconds(15) { timing.preparationDeadlines += 1 }
            try await Task.sleep(for: .seconds(60))
        })
        host.relayFactory = { hosted in
            hosted.deviceLinkRelay().map { LinkPermissionRelay(binding: $0.binding) }
        }
        host.bind(connection: fixture.store, profileID: owner, projects: { [] },
                  start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        XCTAssertTrue(host.needsLinkConsent)
        XCTAssertTrue(host.wantsDeviceLinkConsent(for: fixture.grant.session.key))
        XCTAssertFalse(host.wantsDeviceLinkConsent(for: NativeAccountKey(issuer: fixture.issuer, ownerId: "another-account")))
        return (fixture, host, timing)
    }
}

private struct LinkPermissionHandshake: NativeHostedHandshaking {
    func handshake(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeHostedHandshake {
        .init(serverVersion: "0.19.45", protocolVersion: 1, minClientProtocol: 1, maxClientProtocol: 1,
              capabilities: [NativeSession.deviceLinkCapability])
    }
}
@MainActor private final class LinkPermissionTiming { var preparationDeadlines = 0 }
private final class LinkPermissionStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}
@MainActor private final class LinkPermissionRelay: NativeDeviceLinkRelaying {
    nonisolated let binding: NativeDeviceLinkBinding
    init(binding: NativeDeviceLinkBinding) { self.binding = binding }
    func receive(_ handler: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        try await handler(.ready)
        try await Task.sleep(for: .seconds(60))
    }
    func offer() async throws -> NativeDeviceLinkOffer {
        .init(linkID: String(repeating: "A", count: 32), accountBinding: binding.accountBinding,
              expiresAt: Date().addingTimeInterval(300))
    }
    func links() async throws -> [NativeDeviceLinkRelayLink] { [] }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {}
    func send(linkID: String, frame: String) async throws {}
    func confirm(linkID: String) async throws -> Bool { false }
    func acknowledge(id: String) async throws {}
    func revoke(linkID: String) async throws {}
}
