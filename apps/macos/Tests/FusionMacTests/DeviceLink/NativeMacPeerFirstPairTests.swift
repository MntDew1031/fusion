#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeMacPeerFirstPairTests: XCTestCase {
    func testMatchingWordsApproveBothRoutesForTheSameAuthorizedAccount() async throws {
        let hostRecovery = recovery(), guestRecovery = recovery()
        let host = NativeMacPeerFirstPair(recovery: hostRecovery)
        let guest = NativeMacPeerFirstPair(recovery: guestRecovery)
        defer { host.cancel(); guest.cancel() }
        let hostAccess = try accountAccess(owner: "synthetic-owner", installation: hostRecovery.installation)
        let guestAccess = try accountAccess(owner: "synthetic-owner", installation: guestRecovery.installation)
        host.bindPairingAccount { hostAccess }
        guest.bindPairingAccount { guestAccess }
        try await compare(host, with: guest)
        XCTAssertEqual(host.comparisonDisclosure, "Approving links these Macs on your home network and through Fusion Web.")
        XCTAssertEqual(guest.comparisonDisclosure, host.comparisonDisclosure)
        try await host.approve()
        XCTAssertNil(hostRecovery.record)
        try await guest.approve()
        try await wait { host.isPaired && guest.isPaired }
        let left = try XCTUnwrap(hostRecovery.record), right = try XCTUnwrap(guestRecovery.record)
        XCTAssertEqual(left.paired.linkId, right.paired.linkId)
        XCTAssertEqual(left.paired.origin, hostAccess.account.issuer.rawValue)
        XCTAssertEqual(left.paired.accountBinding, NativeDeviceLinkRelay.accountBinding(for: hostAccess.account))
        XCTAssertEqual(left.session, hostAccess.web?.binding.sessionID)
        XCTAssertEqual(right.session, guestAccess.web?.binding.sessionID)
        XCTAssertNotEqual(left.session, right.session)
        XCTAssertEqual(left.fusionWebAllowed, true)
        XCTAssertEqual(right.fusionWebAllowed, true)
    }

    func testDifferentAccountsStayHomeNetworkOnlyDespiteBothPermissions() async throws {
        let hostRecovery = recovery(), guestRecovery = recovery()
        let host = NativeMacPeerFirstPair(recovery: hostRecovery)
        let guest = NativeMacPeerFirstPair(recovery: guestRecovery)
        defer { host.cancel(); guest.cancel() }
        let a = try accountAccess(owner: "synthetic-a", installation: hostRecovery.installation)
        let b = try accountAccess(owner: "synthetic-b", installation: guestRecovery.installation)
        host.bindPairingAccount { a }
        guest.bindPairingAccount { b }
        try await compare(host, with: guest)
        XCTAssertEqual(host.comparisonDisclosure, "Approving links these Macs on your home network.")
        XCTAssertEqual(guest.comparisonDisclosure, host.comparisonDisclosure)
        try await host.approve()
        try await guest.approve()
        try await wait { host.isPaired && guest.isPaired }
        XCTAssertEqual(hostRecovery.record?.paired.origin, NativeMacPeerFirstPair.nearbyOrigin)
        XCTAssertEqual(hostRecovery.record?.fusionWebAllowed, false)
        XCTAssertEqual(guestRecovery.record?.fusionWebAllowed, false)
    }

    func testMissingDeviceLinkPermissionNamesTheOtherMacAndKeepsWebOff() async throws {
        let hostRecovery = recovery(), guestRecovery = recovery()
        let host = NativeMacPeerFirstPair(recovery: hostRecovery)
        let guest = NativeMacPeerFirstPair(recovery: guestRecovery)
        defer { host.cancel(); guest.cancel() }
        let current = try accountAccess(owner: "synthetic-owner", installation: hostRecovery.installation)
        host.bindPairingAccount(computerName: { "Host Mac" }) { current }
        guest.bindPairingAccount(computerName: { "Guest Mac" }) {
            .init(account: current.account, hasDeviceLinkPermission: false, web: nil)
        }
        XCTAssertTrue(guest.needsPermissionBeforeWords)
        try await compare(host, with: guest)
        XCTAssertEqual(host.pairingScope, .needsPermissionThere("Guest Mac"))
        XCTAssertTrue(host.comparisonDisclosure.contains("Guest Mac needs Device Link permission"))
        XCTAssertTrue(guest.comparisonDisclosure.contains("on your home network"))
        try await host.approve()
        try await guest.approve()
        try await wait { host.isPaired && guest.isPaired }
        XCTAssertEqual(hostRecovery.record?.fusionWebAllowed, false)
        XCTAssertEqual(guestRecovery.record?.fusionWebAllowed, false)
    }

    private func accountAccess(owner: String, installation: UUID) throws -> NativeMacPeerFirstPair.AccountAccess {
        let issuer = try NativeIssuer("https://127.0.0.1:42123")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
            account: .init(ownerId: owner, displayName: "Test Mac", email: "linked-fixture@example.test"),
            expiresAt: Date().addingTimeInterval(600), capabilities: NativeCapability.allCases,
            consentScopes: [.deviceLink])
        let grant = NativeSessionGrant(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
        let web = NativeMacPeerWebFallbackClient(grant: grant, installationID: installation, advertised: true,
            authorize: { throw NativeDeviceLinkRelayError.transportUnavailable })
        return .init(account: session.key, hasDeviceLinkPermission: true, web: web)
    }

    func testTwoNewProfilesSaveOnlyAfterBothMacsApproveAndKeepWebOff() async throws {
        let hostRecovery = recovery()
        let guestRecovery = recovery()
        let host = NativeMacPeerFirstPair(recovery: hostRecovery)
        let guest = NativeMacPeerFirstPair(recovery: guestRecovery)
        defer { host.cancel(); guest.cancel() }
        let directory = Offers()
        let code = try await host.create(over: directory.transport)
        try await guest.join(code: code, over: directory.transport)
        try await wait { !host.words.isEmpty && !guest.words.isEmpty }
        XCTAssertEqual(host.words, guest.words)
        XCTAssertNil(hostRecovery.record)
        XCTAssertNil(guestRecovery.record)
        try await host.approve()
        XCTAssertNil(hostRecovery.record)
        XCTAssertNil(guestRecovery.record)
        try await guest.approve()
        try await wait { host.isPaired && guest.isPaired }
        XCTAssertEqual(hostRecovery.record?.paired.linkId, guestRecovery.record?.paired.linkId)
        XCTAssertEqual(hostRecovery.record?.pairRole, .host)
        XCTAssertEqual(guestRecovery.record?.pairRole, .guest)
        XCTAssertEqual(hostRecovery.record?.homeNetworkAllowed, true)
        XCTAssertEqual(guestRecovery.record?.homeNetworkAllowed, true)
        XCTAssertEqual(hostRecovery.record?.fusionWebAllowed, false)
        XCTAssertEqual(guestRecovery.record?.fusionWebAllowed, false)
    }

    func testCancelAfterOneApprovalPreventsSavingOrLateApproval() async throws {
        let hostRecovery = recovery()
        let guestRecovery = recovery()
        let host = NativeMacPeerFirstPair(recovery: hostRecovery)
        let guest = NativeMacPeerFirstPair(recovery: guestRecovery)
        defer { host.cancel(); guest.cancel() }
        let directory = Offers()
        let code = try await host.create(over: directory.transport)
        try await guest.join(code: code, over: directory.transport)
        try await wait { !host.words.isEmpty && !guest.words.isEmpty }
        try await host.approve()
        guest.cancel()
        do {
            try await guest.approve()
            XCTFail("A canceled attempt accepted a late approval")
        } catch {}
        XCTAssertNil(hostRecovery.record)
        XCTAssertNil(guestRecovery.record)
        XCTAssertTrue(guest.words.isEmpty)
    }

    func testVerifiedSavedPairSurvivesOpeningTheScreenAgain() async throws {
        let installation = UUID()
        let profile = Memory()
        let witness = Memory()
        let host = NativeMacPeerFirstPair(recovery: .init(installation: installation, profile: profile, witness: witness))
        let guest = NativeMacPeerFirstPair(recovery: recovery())
        defer { host.cancel(); guest.cancel() }
        let directory = Offers()
        let code = try await host.create(over: directory.transport)
        XCTAssertEqual(code.count, 8)
        try await guest.join(code: code.lowercased(), over: directory.transport)
        try await wait { !host.words.isEmpty && !guest.words.isEmpty }
        try await guest.approve()
        try await host.approve()
        try await wait { host.isPaired && guest.isPaired }
        host.cancel()

        let reopened = NativeMacPeerFirstPair(recovery: .init(installation: installation, profile: profile, witness: witness))
        try reopened.readSavedPair()
        XCTAssertTrue(reopened.isPaired)
        let savedProfile = try XCTUnwrap(profile.load())
        let savedWitness = try XCTUnwrap(witness.load())
        do {
            _ = try await reopened.create(over: .loopback)
            XCTFail("A saved pair must not start a second invitation")
        } catch {}
        do {
            try await reopened.join(code: code, over: directory.transport)
            XCTFail("A saved pair must not join another invitation")
        } catch {}
        XCTAssertEqual(try profile.load(), savedProfile)
        XCTAssertEqual(try witness.load(), savedWitness)

        let copied = NativeMacPeerFirstPair(recovery: .init(installation: UUID(), profile: profile, witness: witness))
        XCTAssertThrowsError(try copied.readSavedPair())
    }

    func test531LocalRevocationAllowsFreshComparisonAfterRestart() async throws {
        let installation = UUID()
        let profile = Memory(), witness = Memory()
        let saved = NativeMacPeerRecoveryStore(installation: installation, profile: profile, witness: witness)
        let oldHost = NativeMacPeerFirstPair(recovery: saved)
        let oldGuest = NativeMacPeerFirstPair(recovery: recovery())
        defer { oldHost.cancel(); oldGuest.cancel() }
        try await compare(oldHost, with: oldGuest)
        try await oldHost.approve()
        try await oldGuest.approve()
        try await wait { oldHost.isPaired && oldGuest.isPaired }
        let oldRecord = try XCTUnwrap(saved.record)
        oldHost.cancel()
        try saved.revokeSavedPair()
        let revoked = try XCTUnwrap(profile.load())

        let restarted = NativeMacPeerRecoveryStore(installation: installation, profile: profile, witness: witness)
        let host = NativeMacPeerFirstPair(recovery: restarted)
        let guest = NativeMacPeerFirstPair(recovery: recovery())
        defer { host.cancel(); guest.cancel() }
        try host.readSavedPair()
        XCTAssertFalse(host.isPaired)
        try await compare(host, with: guest)
        XCTAssertEqual(try profile.load(), revoked)
        try await host.approve()
        XCTAssertEqual(try profile.load(), revoked, "One approval must leave the protected revocation in place")
        try await guest.approve()
        try await wait { host.isPaired && guest.isPaired }
        let replacement = try XCTUnwrap(restarted.record)
        XCTAssertNotEqual(replacement.paired.linkId, oldRecord.paired.linkId)
        XCTAssertGreaterThan(replacement.revision, oldRecord.revision)
        XCTAssertEqual(replacement.fusionWebAllowed, false)
    }

    func test531UnpairFencesTheLiveCarrierWhileSharingIsOffAndRejectsRestoredProfile() async throws {
        let installation = UUID()
        let profile = Memory(), witness = Memory()
        let saved = NativeMacPeerRecoveryStore(installation: installation, profile: profile, witness: witness)
        var sharing = true
        let host = NativeMacPeerFirstPair(recovery: saved, ownerIsCurrent: { sharing })
        let guest = NativeMacPeerFirstPair(recovery: recovery())
        defer { host.cancel(); guest.cancel() }
        try await pair(host, with: guest)
        let oldID = try XCTUnwrap(host.localPairID)
        let carrier = try XCTUnwrap(host.workspaceLink)
        let previous = try XCTUnwrap(profile.load())
        sharing = false

        try await host.unpairWorkspace()
        XCTAssertNil(carrier.linkedID)
        XCTAssertFalse(carrier.canCarryApplication)
        XCTAssertNil(host.workspaceLink)
        XCTAssertNil(host.localPairID)
        XCTAssertFalse(host.isPaired)
        XCTAssertEqual(saved.record?.paired.linkId, oldID)
        XCTAssertEqual(saved.record?.revoked, true)

        let restarted = NativeMacPeerFirstPair(recovery: .init(installation: installation, profile: profile, witness: witness))
        try restarted.readSavedPair()
        XCTAssertNil(restarted.localPairID)
        XCTAssertFalse(restarted.isPaired)
        let copied = NativeMacPeerFirstPair(recovery: .init(installation: UUID(), profile: profile, witness: witness))
        XCTAssertThrowsError(try copied.readSavedPair()) {
            XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .copied)
        }
        try profile.save(previous)
        XCTAssertThrowsError(try restarted.readSavedPair()) {
            XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .olderState)
        }
        XCTAssertNil(restarted.workspaceLink)
    }

    func test531FailedUnpairKeepsTheProtectedPairAndCanRetryWithTrafficOff() async throws {
        let profile = Memory(), witness = Memory()
        let installation = UUID()
        let saved = NativeMacPeerRecoveryStore(installation: installation, profile: profile, witness: witness)
        let host = NativeMacPeerFirstPair(recovery: saved)
        let guest = NativeMacPeerFirstPair(recovery: recovery())
        defer { host.cancel(); guest.cancel() }
        try await pair(host, with: guest)
        let linkID = try XCTUnwrap(host.localPairID)
        let carrier = try XCTUnwrap(host.workspaceLink)
        let originalProfile = try XCTUnwrap(profile.load())
        let originalWitness = try XCTUnwrap(witness.load())
        witness.setWriteAllowance(0)

        do {
            try await host.unpairWorkspace()
            XCTFail("Unpair reported success without a protected write")
        } catch NativeMacPeerRecoveryFailure.unavailable {}
        XCTAssertEqual(try profile.load(), originalProfile)
        XCTAssertEqual(try witness.load(), originalWitness)
        XCTAssertEqual(host.localPairID, linkID, "A retry must still address the same link")
        XCTAssertEqual(host.workspaceConnection, .offline)
        XCTAssertNil(host.workspaceLink)
        XCTAssertNil(carrier.linkedID)
        do {
            try await host.reconnectWorkspace(over: .loopback)
            XCTFail("Sharing resumed after Unpair failed")
        } catch NativeMacPeerLink.Failure.notPaired {}

        witness.setWriteAllowance(nil)
        profile.setWriteAllowance(0)
        do {
            try await host.unpairWorkspace()
            XCTFail("Unpair reported success before the protected transaction settled")
        } catch NativeMacPeerRecoveryFailure.unavailable {}
        XCTAssertEqual(try profile.load(), originalProfile)
        XCTAssertNotEqual(try witness.load(), originalWitness)
        XCTAssertNil(host.workspaceLink)

        let reopened = NativeMacPeerFirstPair(recovery: .init(installation: installation, profile: profile, witness: witness))
        XCTAssertThrowsError(try reopened.readSavedPair())
        XCTAssertNil(reopened.workspaceLink)
        profile.setWriteAllowance(nil)
        try reopened.readSavedPair()
        XCTAssertFalse(reopened.isPaired)
        try await host.unpairWorkspace()
        XCTAssertEqual(saved.record?.revoked, true)
        XCTAssertNil(host.localPairID)
    }

    func test531InterruptedLocalPairReplacementReopensTheExactStagedPair() async throws {
        for interruptedAfterProfileWrite in [false, true] {
            let installation = UUID()
            let profile = Memory(), witness = Memory()
            let saved = NativeMacPeerRecoveryStore(installation: installation, profile: profile, witness: witness)
            let original = try localPair(linkID: String(repeating: "a", count: 32))
            let replacement = try localPair(linkID: String(repeating: "b", count: 32))
            try saved.create(material: original.material, binding: original.binding, role: .host,
                             allowHomeNetworkAfterComparison: true)
            let stale = NativeMacPeerFirstPair(recovery: .init(installation: installation, profile: profile, witness: witness))
            defer { stale.cancel() }
            try stale.readSavedPair()
            try saved.revokeSavedPair()
            let tombstone = try XCTUnwrap(profile.load())
            if interruptedAfterProfileWrite {
                witness.setWriteAllowance(1)
            } else {
                profile.setWriteAllowance(0)
            }
            XCTAssertThrowsError(try saved.create(material: replacement.material, binding: replacement.binding,
                                                   role: .host, allowHomeNetworkAfterComparison: true)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .unavailable)
            }
            if !interruptedAfterProfileWrite { XCTAssertEqual(try profile.load(), tombstone) }
            profile.setWriteAllowance(nil)
            witness.setWriteAllowance(nil)

            let reopened = NativeMacPeerRecoveryStore(installation: installation, profile: profile, witness: witness)
            let verified = try XCTUnwrap(reopened.loadLocalFirstPair())
            XCTAssertEqual(verified.paired.linkId, replacement.material.linkId)
            XCTAssertEqual(verified.session, replacement.binding.sessionID)
            XCTAssertEqual(verified.revision, 3)
            XCTAssertNotEqual(verified.revoked, true)
            XCTAssertThrowsError(try reopened.revokeLocalFirstPair(linkID: original.material.linkId)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .unavailable)
            }
            XCTAssertEqual(try reopened.loadLocalFirstPair()?.paired.linkId, replacement.material.linkId)
            var publishedInvitation = false
            do {
                try await stale.reconnectWorkspace(over: .loopback, publishLoopback: { _ in
                    publishedInvitation = true
                    stale.cancel()
                })
                XCTFail("A coordinator for the retired pair reconnected its successor")
            } catch NativeMacPeerLink.Failure.notPaired {}
            XCTAssertFalse(publishedInvitation)
            XCTAssertEqual(stale.localPairID, original.material.linkId)
            try profile.save(tombstone)
            XCTAssertThrowsError(try reopened.loadLocalFirstPair()) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .olderState)
            }
        }
    }

    func testSettingsWorkspaceKeepsTheProtectedPairWhenBothAppsReopen() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-settings-pair-" + UUID().uuidString)
        let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
        for directory in [root, left, right] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let leftInstallation = UUID(), rightInstallation = UUID()
        let leftProfile = LocalProfileID(), rightProfile = LocalProfileID()
        let previous = NativeMacLinkedDevices.firstPairFixture
        defer { NativeMacLinkedDevices.firstPairFixture = previous }
        func openWorkspace(_ coordinator: NativeMacPeerFirstPair, for profile: LocalProfileID) -> NativeMacLinkedDevices {
            NativeMacLinkedDevices.firstPairFixture = coordinator
            let workspace = NativeMacLinkedDevices()
            workspace.bind(.init(profile: profile, credential: nil))
            return workspace
        }

        let host = try NativeMacPeerFirstPairQA.prepare(profileRoot: left, installation: leftInstallation)
        let guest = try NativeMacPeerFirstPairQA.prepare(profileRoot: right, installation: rightInstallation)
        let hostsWorkspace = openWorkspace(host, for: leftProfile)
        let guestsWorkspace = openWorkspace(guest, for: rightProfile)
        defer { hostsWorkspace.finish(); guestsWorkspace.finish() }
        hostsWorkspace.setEnabled(true)
        guestsWorkspace.setEnabled(true)
        let directory = Offers()
        let code = try await host.create(over: directory.transport)
        try await guest.join(code: code, over: directory.transport)
        try await wait { !host.words.isEmpty && !guest.words.isEmpty }
        try await host.approve()
        try await guest.approve()
        try await wait { host.isPaired && guest.isPaired }
        host.finishSettingsPairing()
        guest.finishSettingsPairing()
        let initialLinkID = try XCTUnwrap(hostsWorkspace.nearbyWorkspaceLink?.applicationScope?.linkID)
        XCTAssertEqual(guestsWorkspace.nearbyWorkspaceLink?.applicationScope?.linkID, initialLinkID)
        hostsWorkspace.finish()
        guestsWorkspace.finish()

        func reopen(_ profileRoot: URL, _ installation: UUID, _ profile: LocalProfileID) throws
            -> (NativeMacLinkedDevices, NativeMacPeerFirstPair, ProofFileStorage, NativeDeviceLinkMaterial) {
            let store = try ProofFileStorage(directory: profileRoot.appendingPathComponent("nearby-pair-profile"))
            let saved = try XCTUnwrap(store.load())
            let reopened = try NativeMacPeerFirstPairQA.prepare(profileRoot: profileRoot, installation: installation)
            let workspace = openWorkspace(reopened, for: profile)
            XCTAssertTrue(workspace.isAvailable, "The pairing saved by Settings must be available to the workspace")
            XCTAssertFalse(workspace.isEnabled)
            XCTAssertNil(workspace.nearbyWorkspaceLink)
            workspace.setEnabled(true)
            XCTAssertTrue(workspace.isPaired)
            XCTAssertNil(workspace.pairingCode, "Reopening the saved pair must not need a new code")
            XCTAssertEqual(try store.load(), saved, "Enabling the existing pair must not rewrite its identity")
            let record = try JSONDecoder().decode(NativeMacPeerRecoveryStore.Record.self, from: saved)
            XCTAssertEqual(record.paired.linkId, initialLinkID)
            return (workspace, reopened, store, record.paired)
        }
        let (leftWorkspace, reopenedHost, leftStore, leftMaterial) = try reopen(left, leftInstallation, leftProfile)
        let (rightWorkspace, reopenedGuest, rightStore, rightMaterial) = try reopen(right, rightInstallation, rightProfile)
        defer { leftWorkspace.finish(); rightWorkspace.finish() }

        var invitation: NativeMacPeerLocalBootstrap.SavedPairInvitation?
        let reconnectHost = Task {
            try await reopenedHost.reconnectWorkspace(over: .loopback, publishLoopback: { invitation = $0 })
        }
        defer { reconnectHost.cancel() }
        try await wait { invitation != nil }
        XCTAssertNil(leftWorkspace.nearbyWorkspaceLink, "Advertising alone must not connect the workspace")
        try await reopenedGuest.reconnectWorkspace(over: .loopback, loopbackInvitation: XCTUnwrap(invitation))
        try await reconnectHost.value
        try await wait { leftWorkspace.nearbyWorkspaceLink != nil && rightWorkspace.nearbyWorkspaceLink != nil }
        for (workspace, coordinator, store, material) in [
            (leftWorkspace, reopenedHost, leftStore, leftMaterial),
            (rightWorkspace, reopenedGuest, rightStore, rightMaterial)
        ] {
            XCTAssertEqual(workspace.nearbyWorkspaceLink?.applicationScope?.linkID, material.linkId)
            XCTAssertNil(coordinator.code)
            XCTAssertTrue(coordinator.words.isEmpty)
            let retained = try JSONDecoder().decode(NativeMacPeerRecoveryStore.Record.self,
                                                   from: XCTUnwrap(store.load()))
            XCTAssertEqual(retained.paired, material)
        }
        leftWorkspace.setEnabled(false)
        XCTAssertNil(leftWorkspace.nearbyWorkspaceLink)
        do {
            try await reopenedHost.reconnectWorkspace(over: .loopback)
            XCTFail("An old Connect action cannot reopen the pair while sharing is Off")
        } catch NativeMacPeerLink.Failure.notPaired {}
        try await wait { rightWorkspace.nearbyWorkspaceLink == nil }
        XCTAssertEqual(rightWorkspace.statusText, "Offline")
        XCTAssertTrue(leftWorkspace.isAvailable)
        leftWorkspace.setEnabled(true)
        XCTAssertTrue(leftWorkspace.isPaired, "Turning Off must preserve the saved pairing")
        leftWorkspace.bind(.init(profile: LocalProfileID(), credential: nil))
        XCTAssertFalse(leftWorkspace.isAvailable)
        leftWorkspace.setEnabled(true)
        XCTAssertFalse(leftWorkspace.isEnabled)
        do {
            try await reopenedHost.reconnectWorkspace(over: .loopback)
            XCTFail("Another profile cannot reopen the protected pairing")
        } catch NativeMacPeerLink.Failure.notPaired {}
    }

    func testAnInactiveOwnerCannotCreateAnInvitation() async throws {
        let store = recovery()
        let host = NativeMacPeerFirstPair(recovery: store, ownerIsCurrent: { false })
        do {
            _ = try await host.create(over: .loopback)
            XCTFail("An inactive owner started a pairing invitation")
        } catch {}
        XCTAssertEqual(host.state, .idle)
        XCTAssertNil(host.code)
        XCTAssertNil(store.record)
    }

    func testCodeAcceptsSeparatorsAndLookalikeLetters() throws {
        let code = try XCTUnwrap(NativeMacPeerFirstPair.Code(" oIl2 - 3aB9 "))
        XCTAssertEqual(code.slot, "01")
        XCTAssertEqual(code.secret, "123AB9")
        XCTAssertEqual(code.grouped, "0112 3AB9")
        XCTAssertEqual(NativeMacPeerFirstPair.Code(code.grouped), code)
        XCTAssertNil(NativeMacPeerFirstPair.Code("0112 3AB"))
        XCTAssertNil(NativeMacPeerFirstPair.Code("0112 3UB9"))
        XCTAssertNil(NativeMacPeerFirstPair.Code("0112 3ĀB9"))
    }

    func testMalformedCodeDoesNotDiscoverOrConsumeTheOtherMacsCode() async throws {
        let host = NativeMacPeerFirstPair(recovery: recovery())
        let guest = NativeMacPeerFirstPair(recovery: recovery())
        defer { host.cancel(); guest.cancel() }
        let directory = Offers()
        let code = try await host.create(over: directory.transport)
        do {
            try await guest.join(code: "123-", over: directory.transport)
            XCTFail("A partial code should fail before discovery")
        } catch let error as NativeMacPeerFirstPair.Problem {
            XCTAssertEqual(error, .invalidCode)
        }
        XCTAssertEqual(guest.state, .failed(.invalidCode))
        XCTAssertEqual(NativeMacPeerFirstPair.Problem.invalidCode.message,
                       "A code has 8 letters and digits. Check it and try again.")
        XCTAssertEqual(directory.discoveryCount, 0)
        XCTAssertEqual(host.code, code)
    }

    func testWrongCodeClosesThatOfferWithoutSavingEitherMac() async throws {
        let left = recovery(), right = recovery()
        let host = NativeMacPeerFirstPair(recovery: left)
        let guest = NativeMacPeerFirstPair(recovery: right)
        defer { host.cancel(); guest.cancel() }
        let directory = Offers()
        let code = try await host.create(over: directory.transport)
        let wrong = String(code.dropLast()) + (code.last == "8" ? "9" : "8")
        try await guest.join(code: wrong, over: directory.transport)
        try await wait { !host.words.isEmpty && !guest.words.isEmpty }
        try await host.approve()
        _ = try? await guest.approve()
        try await wait { host.state == .failed(.wrongCode) && guest.state == .failed(.wrongCode) }
        XCTAssertNil(left.record)
        XCTAssertNil(right.record)
        XCTAssertNil(host.code)
    }

    func testAmbiguousSlotPreservesBothInvitationsAndDeclineReachesOtherMac() async throws {
        let host = NativeMacPeerFirstPair(recovery: recovery())
        let guest = NativeMacPeerFirstPair(recovery: recovery())
        defer { host.cancel(); guest.cancel() }
        let directory = Offers()
        let code = try await host.create(over: directory.transport)
        let match = try XCTUnwrap(directory.matches.first)
        directory.matches.append(.init(id: UUID(), endpoint: match.endpoint, slot: match.slot))
        do {
            try await guest.join(code: code, over: directory.transport)
            XCTFail("Ambiguous hint must not contact a Mac")
        } catch let error as NativeMacPeerFirstPair.Problem {
            XCTAssertEqual(error, .ambiguous)
        }
        XCTAssertEqual(host.code, code)
        directory.matches.removeLast()
        try await guest.join(code: code, over: directory.transport)
        try await wait { !host.words.isEmpty && !guest.words.isEmpty }
        await guest.decline()
        try await wait { host.state == .failed(.declined) }
        XCTAssertEqual(guest.state, .idle)
    }

    @MainActor private final class Offers {
        var matches: [NativeMacPeerNearbyDiscovery.Match] = []
        var discoveryCount = 0
        var transport: NativeMacPeerDirectTransport {
            .loopbackFirstPair(offers: {
                self.discoveryCount += 1
                return self.matches
            }, publish: { self.matches.append($0) })
        }
    }

    private func recovery() -> NativeMacPeerRecoveryStore {
        .init(installation: UUID(), profile: Memory(), witness: Memory())
    }

    private func compare(_ host: NativeMacPeerFirstPair, with guest: NativeMacPeerFirstPair) async throws {
        let directory = Offers()
        let code = try await host.create(over: directory.transport)
        try await guest.join(code: code, over: directory.transport)
        try await wait { !host.words.isEmpty && !guest.words.isEmpty }
        XCTAssertEqual(host.words, guest.words)
    }

    private func pair(_ host: NativeMacPeerFirstPair, with guest: NativeMacPeerFirstPair) async throws {
        try await compare(host, with: guest)
        try await host.approve()
        try await guest.approve()
        try await wait { host.isPaired && guest.isPaired }
    }

    private func localPair(linkID: String) throws -> (binding: NativeDeviceLinkBinding, material: NativeDeviceLinkMaterial) {
        let binding = try NativeMacPeerFirstPair.binding(for: UUID())
        let material = NativeDeviceLinkMaterial(origin: binding.issuer.rawValue, accountBinding: binding.accountBinding,
            linkId: linkID, localPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 1, count: 32)),
            peerPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 2, count: 32)),
            sendKey: Data(repeating: 3, count: 32), receiveKey: Data(repeating: 4, count: 32))
        return (binding, material)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("The pairing state did not settle")
                throw NativeMacPeerLink.Failure.unavailable
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private final class Memory: NativeDeviceLinkSecretStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var value: Data?
        private var writesRemaining: Int?

        func setWriteAllowance(_ count: Int?) {
            lock.withLock { writesRemaining = count }
        }

        func load() throws -> Data? { lock.withLock { value } }
        func save(_ data: Data) throws {
            try lock.withLock {
                if let writesRemaining {
                    guard writesRemaining > 0 else { throw CocoaError(.fileWriteOutOfSpace) }
                    self.writesRemaining = writesRemaining - 1
                }
                value = data
            }
        }
        func delete() throws { lock.withLock { value = nil } }
    }
}
#endif
