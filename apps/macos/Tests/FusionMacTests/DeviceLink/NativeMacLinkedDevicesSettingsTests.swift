#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMacLinkedDevicesSettingsTests: XCTestCase {
    func testOwnerOpensStorageOnlyAfterOptInAndDropsItOnAccountChange() throws {
        let profile = LocalProfileID()
        let account = try NativeAccountKey(issuer: NativeIssuer("https://example.test"), ownerId: "sample-owner")
        let credential = NativeCredentialKey(account: account, sessionId: UUID())
        var opened: [NativeAccountKey?] = []
        let owner = NativeMacLinkedDevices { receivedProfile, receivedAccount in
            XCTAssertEqual(receivedProfile, profile)
            opened.append(receivedAccount)
            return try self.settings(installation: UUID(), pairRecord: Storage(), pairWitness: Storage(), preferences: Storage())
        }
        defer { owner.finish() }
        owner.bind(.init(profile: profile, credential: nil))
        XCTAssertTrue(owner.isAvailable)
        XCTAssertFalse(owner.isEnabled)
        XCTAssertNil(owner.firstPair)
        XCTAssertTrue(opened.isEmpty)

        owner.setEnabled(true)
        let prior = try XCTUnwrap(owner.firstPair)
        XCTAssertEqual(opened, [nil])
        owner.bind(.init(profile: profile, credential: credential))
        XCTAssertFalse(owner.isEnabled)
        XCTAssertNil(owner.firstPair)
        XCTAssertEqual(opened, [nil])
        owner.setEnabled(true)
        XCTAssertFalse(owner.firstPair === prior)
        XCTAssertEqual(opened, [nil, account])
        owner.bind(.init(profile: profile, credential: .init(account: account, sessionId: UUID())))
        XCTAssertFalse(owner.isEnabled)
        XCTAssertNil(owner.nearbyWorkspaceLink)
    }

    func testFreshAndExplicitlyOffProfilesNeverOpenThePairStore() throws {
        let profile = LocalProfileID()
        let scope = NativeMacLinkedDevices.Scope(profile: profile, credential: nil)
        let enabled = Storage()
        let pairRecord = Storage(), pairWitness = Storage(), preferences = Storage()
        let installation = UUID()
        var opens = 0
        func owner() -> NativeMacLinkedDevices {
            NativeMacLinkedDevices(openLocalSettings: { received, _ in
                XCTAssertEqual(received, profile)
                opens += 1
                return try self.settings(installation: installation, pairRecord: pairRecord,
                                         pairWitness: pairWitness, preferences: preferences)
            }, openEnabledPreference: { received in
                XCTAssertEqual(received, profile)
                return enabled
            })
        }

        let first = owner()
        first.bind(scope)
        XCTAssertFalse(first.isEnabled)
        XCTAssertNil(first.firstPair)
        XCTAssertNil(first.nearbyWorkspaceLink)
        XCTAssertEqual(opens, 0)
        XCTAssertNil(try enabled.load())
        first.setEnabled(true)
        XCTAssertTrue(first.isEnabled)
        XCTAssertEqual(opens, 1)
        first.finish()

        let restored = owner()
        restored.bind(scope)
        XCTAssertTrue(restored.isEnabled)
        XCTAssertEqual(opens, 2)
        restored.setEnabled(false)
        XCTAssertNil(restored.nearbyWorkspaceLink)

        let afterOff = owner()
        defer { afterOff.finish() }
        afterOff.bind(scope)
        XCTAssertFalse(afterOff.isEnabled)
        XCTAssertNil(afterOff.firstPair)
        XCTAssertNil(afterOff.client)
        XCTAssertEqual(opens, 2)
    }

    func testUnsavedOffCannotReenableTheAppOwnerWhenTheProfileRebinds() throws {
        let profile = LocalProfileID()
        let scope = NativeMacLinkedDevices.Scope(profile: profile, credential: nil)
        let enabled = Storage()
        var opens = 0
        let links = NativeMacLinkedDevices(openLocalSettings: { _, _ in
            opens += 1
            return try self.settings(installation: UUID(), pairRecord: Storage(),
                                     pairWitness: Storage(), preferences: Storage())
        }, openEnabledPreference: { _ in enabled })
        defer { links.finish() }
        links.bind(scope)
        links.setEnabled(true)
        XCTAssertTrue(links.isEnabled)
        enabled.denyNextReplace()
        links.setEnabled(false)
        XCTAssertTrue(links.enabledChoiceNotSaved)
        links.bind(.init(profile: nil, credential: nil))
        links.bind(scope)
        XCTAssertFalse(links.isEnabled)
        XCTAssertEqual(opens, 1)
        XCTAssertTrue(links.enabledChoiceNotSaved)
        links.retrySavingOff()
        XCTAssertFalse(links.enabledChoiceNotSaved)
        let saved = try XCTUnwrap(enabled.load())
        XCTAssertFalse(try JSONDecoder().decode(Bool.self, from: saved))
    }

    func testLiveDirectCatalogKeepsTheSamePairAcrossSignOutAndSessionReplacement() async throws {
        let account = try NativeAccountKey(issuer: NativeIssuer("https://example.test"), ownerId: "sample-owner")
        let leftProfile = LocalProfileID()
        let rightProfile = LocalProfileID()
        let leftCatalog = try NativeMacWorkspaceCatalogTests.Fixture(owner: leftProfile)
        let rightCatalog = try NativeMacWorkspaceCatalogTests.Fixture(owner: rightProfile)
        func openOwner(_ fixture: NativeMacWorkspaceCatalogTests.Fixture) -> NativeMacLinkedDevices {
            let pair = NativeMacPeerFirstPair(recovery: .init(installation: UUID(), profile: Storage(), witness: Storage()))
            let settings = NativeMacPeerSettingsStorage(pair: pair, preferences: Storage(), applicationStorage: { _ in Storage() })
            let links = NativeMacLinkedDevices(openLocalSettings: { receivedProfile, receivedAccount in
                XCTAssertEqual(receivedProfile, fixture.owner)
                XCTAssertEqual(receivedAccount, account)
                return settings
            }, makeWorkspaceNames: { NativeDeviceLinkNames(readComputerName: { "Sample Mac" }) })
            links.bind(.init(profile: fixture.owner, credential: .init(account: account, sessionId: UUID())))
            links.bindLocalProjectSource { _ in fixture.choices }
            links.bindLocalCatalog { owner, current, shares in
                NativeMacWorkspaceCatalog(owner: owner, isCurrent: current, sharedProjectIDs: shares, reads: .init(
                    isReady: { true }, projects: { fixture.choices }, sources: { _ in fixture.sources },
                    historyVersion: { _ in fixture.version }, history: { _, _, _ in throw NativeRuntimeError.cancelled }))
            }
            links.setEnabled(true)
            return links
        }

        let left = openOwner(leftCatalog), right = openOwner(rightCatalog)
        defer { left.finish(); right.finish() }
        let host = try XCTUnwrap(left.firstPair)
        let guest = try XCTUnwrap(right.firstPair)
        var offers: [NativeMacPeerNearbyDiscovery.Match] = []
        let transport = NativeMacPeerDirectTransport.loopbackFirstPair(
            offers: { offers }, publish: { offers.append($0) })
        let code = try await host.create(over: transport)
        try await guest.join(code: code, over: transport)
        try await waitForSettings { !host.words.isEmpty && !guest.words.isEmpty }
        try await host.approve()
        try await guest.approve()
        try await waitForSettings { left.client?.connection == .online && right.client?.connection == .online }
        let carrier = try XCTUnwrap(left.nearbyWorkspaceLink)
        let client = try XCTUnwrap(left.client)
        let remote = try XCTUnwrap(right.client)
        let project = leftCatalog.project.grant.id.rawValue
        await left.refreshLocalProjects()

        left.bind(.init(profile: leftProfile, credential: nil))
        guard left.isPaired, left.firstPair === host, left.nearbyWorkspaceLink === carrier,
              left.client === client else {
            return XCTFail("Losing sign-in must keep this profile's active Direct pair and workspace")
        }
        XCTAssertTrue(carrier.isDirectConnected)
        left.setShared(true, projectID: project)
        try await waitForSettings { remote.projects.contains { $0.legacyProjectID == project.uuidString.lowercased() } }
        XCTAssertEqual(left.localSharedProjectIDs, [project])

        left.bind(.init(profile: leftProfile, credential: .init(account: account, sessionId: UUID())))
        XCTAssertTrue(left.isPaired)
        XCTAssertTrue(left.nearbyWorkspaceLink === carrier)
        XCTAssertTrue(left.client === client)
        XCTAssertEqual(left.localSharedProjectIDs, [project])

        left.bind(.init(profile: LocalProfileID(), credential: nil))
        XCTAssertFalse(left.isEnabled)
        XCTAssertNil(left.firstPair)
        XCTAssertNil(left.client)
        XCTAssertTrue(left.localSharedProjectIDs.isEmpty)
    }

    func testTurningLinkedMacsBackOnWhileSignedOutUsesTheSavedPairNamespace() throws {
        let profile = LocalProfileID(), installation = UUID()
        let account = try NativeAccountKey(issuer: NativeIssuer("https://example.test"), ownerId: "sample-owner")
        let pairRecord = Storage(), pairWitness = Storage(), preferences = Storage()
        let binding = try NativeMacPeerFirstPair.binding(for: UUID())
        let localKey = Data(repeating: 1, count: 32), peerKey = Data(repeating: 2, count: 32)
        let linkID = String(repeating: "s", count: 32)
        let recovery = NativeMacPeerRecoveryStore(installation: installation, profile: pairRecord, witness: pairWitness)
        try recovery.create(material: .init(origin: binding.issuer.rawValue, accountBinding: binding.accountBinding,
            linkId: linkID, localPublicKey: NativeDeviceLinkCrypto.base64url(localKey),
            peerPublicKey: NativeDeviceLinkCrypto.base64url(peerKey), sendKey: localKey, receiveKey: peerKey),
            binding: binding, role: .host, allowHomeNetworkAfterComparison: true)
        let originalBytes = try XCTUnwrap(pairRecord.load())
        var opened = [NativeAccountKey?]()
        let links = NativeMacLinkedDevices { _, receivedAccount in
            opened.append(receivedAccount)
            if receivedAccount == account {
                return try self.settings(installation: installation, pairRecord: pairRecord,
                                         pairWitness: pairWitness, preferences: preferences)
            }
            return try self.settings(installation: UUID(), pairRecord: Storage(), pairWitness: Storage(), preferences: Storage())
        }
        defer { links.finish() }
        links.bind(.init(profile: profile, credential: .init(account: account, sessionId: UUID())))
        links.setEnabled(true)
        XCTAssertEqual(links.firstPair?.localPairID, linkID)
        links.bind(.init(profile: profile, credential: nil))
        links.setEnabled(false)
        links.setEnabled(true)
        XCTAssertEqual(links.firstPair?.localPairID, linkID, "Turning Linked Macs back on cannot demand a new code")
        XCTAssertEqual(Set(opened), [account], "Signing out must keep the pair’s original storage namespace")
        XCTAssertEqual(try pairRecord.load(), originalBytes, "A sign-out cannot change a legacy pairing")
    }

    private func waitForSettings(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testPairScopedSharesPauseAndUnpairThroughTheAppOwner() async throws {
        let profile = LocalProfileID(), installation = UUID()
        let pairRecord = Storage(), pairWitness = Storage(), preferences = Storage()
        let binding = try NativeMacPeerFirstPair.binding(for: UUID())
        let localKey = Data(repeating: 1, count: 32), peerKey = Data(repeating: 2, count: 32)
        let recovery = NativeMacPeerRecoveryStore(installation: installation, profile: pairRecord, witness: pairWitness)
        try recovery.create(material: .init(origin: binding.issuer.rawValue, accountBinding: binding.accountBinding,
            linkId: String(repeating: "d", count: 32), localPublicKey: NativeDeviceLinkCrypto.base64url(localKey),
            peerPublicKey: NativeDeviceLinkCrypto.base64url(peerKey), sendKey: localKey, receiveKey: peerKey),
            binding: binding, role: .host, allowHomeNetworkAfterComparison: true)

        let allowedProject = UUID(), otherProject = UUID()
        let scope = NativeMacLinkedDevices.Scope(profile: profile, credential: nil)
        func openOwner() -> NativeMacLinkedDevices {
            let owner = NativeMacLinkedDevices { _, _ in
                try self.settings(installation: installation, pairRecord: pairRecord, pairWitness: pairWitness, preferences: preferences)
            }
            owner.bind(scope)
            owner.bindLocalProjectSource { readProfile in
                XCTAssertEqual(readProfile, profile)
                return [
                    .init(id: allowedProject.uuidString, name: "Sample Project", isAllowed: false),
                    .init(id: otherProject.uuidString, name: "Unapproved Project", isAllowed: false, isEligible: false),
                ]
            }
            XCTAssertFalse(owner.isEnabled)
            owner.setEnabled(true)
            return owner
        }
        let original = openOwner()
        defer { original.finish() }
        XCTAssertTrue(original.isPaired)
        await original.refreshLocalProjects()
        XCTAssertEqual(original.projects.map(\.id), [allowedProject])
        XCTAssertTrue(original.localSharedProjectIDs.isEmpty)
        original.setShared(true, projectID: otherProject)
        XCTAssertTrue(original.localSharedProjectIDs.isEmpty)
        original.setShared(true, projectID: allowedProject)
        XCTAssertEqual(original.localSharedProjectIDs, [allowedProject])

        preferences.denyNextReplace()
        original.setLocalSharingPaused(true)
        XCTAssertTrue(original.localSharingPaused)
        XCTAssertTrue(original.localPauseNotSaved)
        XCTAssertTrue(original.localSharedProjectIDs.isEmpty)
        original.setLocalSharingPaused(true)
        XCTAssertFalse(original.localPauseNotSaved)
        original.finish()

        let reopened = openOwner()
        defer { reopened.finish() }
        await reopened.refreshLocalProjects()
        XCTAssertTrue(reopened.isPaired)
        XCTAssertTrue(reopened.localSharingPaused)
        XCTAssertEqual(reopened.projects.first?.isShared, true)
        XCTAssertTrue(reopened.localSharedProjectIDs.isEmpty)
        reopened.setLocalSharingPaused(false)
        XCTAssertEqual(reopened.localSharedProjectIDs, [allowedProject])
        let earlierConfirmation = try XCTUnwrap(reopened.unpairTarget)
        reopened.setEnabled(false)
        reopened.setEnabled(true)
        reopened.unpair(earlierConfirmation)
        XCTAssertTrue(reopened.isPaired)
        XCTAssertFalse(reopened.isLocalUnpairing)
        await reopened.refreshLocalProjects()
        let currentConfirmation = try XCTUnwrap(reopened.unpairTarget)
        reopened.unpair(currentConfirmation)
        XCTAssertTrue(reopened.localSharedProjectIDs.isEmpty)
        let deadline = ContinuousClock.now + .seconds(3)
        while reopened.isLocalUnpairing, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(reopened.isLocalUnpairing)
        XCTAssertFalse(reopened.isPaired)
        XCTAssertNil(reopened.nearbyWorkspaceLink)
        XCTAssertNil(reopened.errorMessage)
        reopened.finish()

        let afterUnpair = openOwner()
        defer { afterUnpair.finish() }
        XCTAssertFalse(afterUnpair.isPaired)
        XCTAssertTrue(afterUnpair.localSharedProjectIDs.isEmpty)
    }

    private func settings(installation: UUID, pairRecord: Storage, pairWitness: Storage, preferences: Storage) throws
        -> NativeMacPeerSettingsStorage {
        let pair = NativeMacPeerFirstPair(recovery: .init(installation: installation, profile: pairRecord, witness: pairWitness))
        try pair.readSavedPair()
        return .init(pair: pair, preferences: preferences)
    }

    private final class Storage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        private var denyNext = false

        func denyNextReplace() { lock.withLock { denyNext = true } }
        func load() throws -> Data? { lock.withLock { data } }
        func save(_ data: Data) throws { lock.withLock { self.data = data } }
        func delete() throws { lock.withLock { data = nil } }
        func replace(_ data: Data, expected: Data?) throws {
            try lock.withLock {
                if denyNext {
                    denyNext = false
                    throw NativeDeviceLinkStorageError.unavailable
                }
                guard self.data == expected else { throw NativeDeviceLinkStorageError.recordChanged }
                self.data = data
            }
        }
    }
}
#endif
