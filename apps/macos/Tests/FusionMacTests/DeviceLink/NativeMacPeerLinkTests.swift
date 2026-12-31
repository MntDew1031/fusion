import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMacPeerLinkTests: XCTestCase {
    func testMacPeerDefaultsOffAndRequiresAdvertisedSupport() async throws {
        let relay = try PeerFixture()
        let supported = relay.client(.left)
        XCTAssertNil(NativeMacPeerLink(relay: supported, host: { _ in XCTFail() }, controller: { _ in XCTFail() }))
        XCTAssertNil(NativeMacPeerLink(enabled: true, relay: relay.client(.left, supported: false),
                                      host: { _ in XCTFail() }, controller: { _ in XCTFail() }))
        let calls = await relay.exchange.routing
        XCTAssertEqual(calls, [])
    }

    func testClaimOnlyUsesAnExactMacOfferOnTheSameAccount() async throws {
        for id in ["a-legacy-phone-link", PeerExchange.linkID] {
            let relay = try PeerFixture()
            let receiver = Inbox()
            let claimant = try makePeer(relay.client(.right), receiver)
            if id == PeerExchange.linkID { await relay.exchange.setForeignOffer() }
            do {
                try await claimant.claim(linkID: id, code: "123456")
                XCTFail("Claimed an offer outside the exact Mac account scope")
            } catch let error as NativeMacPeerLink.Failure {
                XCTAssertEqual(error, .unknownOffer)
            }
            let calls = await relay.exchange.routing
            XCTAssertEqual(calls, [.list])
            XCTAssertNil(claimant.linkedID)
        }
    }

    func testOnePairingRoutesRequestsAndRepliesInBothDirections() async throws {
        let fixture = try await pair()
        let request = NativeDeviceLinkBody.listProjects(requestId: "same-request")
        let responseA = NativeDeviceLinkBody.projects(requestId: "same-request", projects: [.init(id: "a", name: "Paper")])
        let responseB = NativeDeviceLinkBody.projects(requestId: "same-request", projects: [.init(id: "b", name: "Ink")])

        try await fixture.left.send(request)
        try await fixture.right.send(request)
        try await fixture.right.listen()
        try await fixture.left.listen()
        try await fixture.left.send(responseA)
        try await fixture.right.send(responseB)
        try await fixture.right.listen()
        try await fixture.left.listen()

        XCTAssertEqual(fixture.inboxA.requests, [.message(request)])
        XCTAssertEqual(fixture.inboxA.replies, [responseB])
        XCTAssertEqual(fixture.inboxB.requests, [.message(request)])
        XCTAssertEqual(fixture.inboxB.replies, [responseA])
        let routing = await fixture.relay.exchange.routing
        XCTAssertEqual(routing, [.offer, .list, .claim, .confirm, .confirm])
        XCTAssertEqual(fixture.left.linkedID, PeerExchange.linkID)
        XCTAssertEqual(fixture.right.linkedID, PeerExchange.linkID)

        let priorReceipts = await fixture.relay.exchange.receipts
        try await fixture.left.receive(.frame(id: "phone-frame", linkID: "legacy-phone", frame: "phone-data"))
        try await fixture.left.receive(.revoked(id: "phone-revoked", linkID: "legacy-phone"))
        let receipts = await fixture.relay.exchange.receipts
        XCTAssertEqual(receipts, priorReceipts)
        XCTAssertEqual(fixture.left.linkedID, PeerExchange.linkID)
    }

    func testOwnerKeepsOnePendingFrameAndDeliversItOnceAcrossStreamRestart() async throws {
        let fixture = try await pair()
        let request = NativeDeviceLinkBody.listProjects(requestId: "retry")
        let reply = NativeDeviceLinkBody.projects(requestId: "retry", projects: [])
        await fixture.relay.exchange.refuseNextSend()
        do {
            try await fixture.left.send(request)
            XCTFail("The refused frame was accepted")
        } catch let error as NativeDeviceLinkRelayError {
            XCTAssertEqual(error, .http(status: 429, code: nil))
        }
        do {
            try await fixture.left.send(reply)
            XCTFail("The writer replaced its pending frame")
        } catch let error as NativeMacPeerLink.Failure {
            XCTAssertEqual(error, .busy)
        }
        try await fixture.left.receive(.presenceReset)
        try await fixture.left.receive(.ready)
        try await fixture.left.sendPending()
        let attempts = await fixture.relay.exchange.attempts
        XCTAssertEqual(attempts.suffix(2).count, 2)
        XCTAssertEqual(attempts.suffix(2).first, attempts.last)

        let pending = await fixture.relay.exchange.take(.right)
        let delivery = try XCTUnwrap(pending.first)
        XCTAssertEqual(pending.count, 1)
        try await fixture.right.receive(delivery)
        try await fixture.right.receive(.presenceReset)
        try await fixture.right.receive(.ready)
        try await fixture.right.receive(delivery)
        try await fixture.left.send(reply)
        try await fixture.right.listen()
        XCTAssertEqual(fixture.inboxB.requests, [.message(request)])
        XCTAssertEqual(fixture.inboxB.replies, [reply])

        try await fixture.left.revoke()
        try await fixture.right.listen()
        XCTAssertNil(fixture.left.linkedID)
        XCTAssertNil(fixture.right.linkedID)
        do {
            try await fixture.right.send(reply)
            XCTFail("The revoked owner sent another frame")
        } catch let error as NativeMacPeerLink.Failure {
            XCTAssertEqual(error, .notPaired)
        }
    }

    func testRecoveryReopensEitherSideWithFreshTrafficKeysAndSameLink() async throws {
        let disks = try makeRecoveryDisks()
        var paired = try await pair(recovery: disks)
        let body = NativeDeviceLinkBody.listProjects(requestId: "continue")
        try await paired.left.send(body)
        try await paired.right.listen()
        let initialAttempts = await paired.relay.exchange.attempts
        let oldWire = try XCTUnwrap(initialAttempts.last)

        let leftInbox = Inbox()
        paired.left = try makePeer(paired.relay.client(.left), leftInbox, recovery: disks.left.open())
        try await paired.left.restore()
        XCTAssertNil(paired.left.linkedID)
        await assertNotReady(paired.left, body)
        try await exchangeSessions(paired)
        try await paired.left.send(body)
        try await paired.right.listen()

        let attempts = await paired.relay.exchange.attempts
        let newWire = try XCTUnwrap(attempts.last)
        XCTAssertNotEqual(try NativeMacPeerSessionWire.decode(oldWire).payload,
                          try NativeMacPeerSessionWire.decode(newWire).payload)
        XCTAssertEqual(paired.inboxB.requests, [.message(body), .message(body)])

        let rightInbox = Inbox()
        paired.right = try makePeer(paired.relay.client(.right), rightInbox, recovery: disks.right.open())
        try await paired.right.restore()
        try await exchangeSessions(paired)
        try await paired.right.send(body)
        try await paired.left.listen()
        XCTAssertEqual(leftInbox.requests, [.message(body)])
        let routing = await paired.relay.exchange.routing
        XCTAssertEqual(routing, [.offer, .list, .claim, .confirm, .confirm, .links, .links])
    }

    func testBothMacsReopenAndAnUnsentMessageWaitsForExplicitSend() async throws {
        let disks = try makeRecoveryDisks()
        var paired = try await pair(recovery: disks)
        let body = NativeDeviceLinkBody.listProjects(requestId: "staged")
        try paired.left.stage(body)
        let leftInbox = Inbox(), rightInbox = Inbox()
        paired.left = try makePeer(paired.relay.client(.left), leftInbox, recovery: disks.left.open())
        paired.right = try makePeer(paired.relay.client(.right), rightInbox, recovery: disks.right.open())
        try await paired.left.restore()
        try await paired.right.restore()
        try await exchangeSessions(paired)
        XCTAssertEqual(leftInbox.requests, [])
        XCTAssertEqual(rightInbox.requests, [])
        XCTAssertTrue(paired.left.hasStagedMessage)
        XCTAssertFalse(paired.left.hasInterruptedDelivery)
        try await paired.left.sendPending()
        try await paired.right.listen()
        try await paired.left.sendPending()
        try await paired.right.listen()
        XCTAssertFalse(paired.left.hasStagedMessage)
        XCTAssertEqual(rightInbox.requests, [.message(body)])
        let routing = await paired.relay.exchange.routing
        XCTAssertEqual(routing, [.offer, .list, .claim, .confirm, .confirm, .links, .links])
    }

    func testDeliveryWithUnknownOutcomeIsNeverReplayedAfterRestart() async throws {
        let disks = try makeRecoveryDisks()
        var paired = try await pair(recovery: disks)
        let body = NativeDeviceLinkBody.listProjects(requestId: "unknown")
        await paired.relay.exchange.interruptNextSendAfterAccepting()
        do {
            try await paired.left.send(body)
            XCTFail("The relay lost the receipt")
        } catch let error as NativeDeviceLinkRelayError {
            XCTAssertEqual(error, .streamInterrupted)
        }
        let inbox = Inbox()
        paired.left = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open())
        paired.right = try makePeer(paired.relay.client(.right), inbox, recovery: disks.right.open())
        try await paired.left.restore()
        try await paired.right.restore()
        try await exchangeSessions(paired)
        XCTAssertTrue(paired.left.hasInterruptedDelivery)
        await expectRestoreFailure(.interruptedSend) { try await paired.left.sendPending() }
        XCTAssertEqual(inbox.requests, [], "Old-session application data never reaches the replacement host")
        try paired.left.discardInterruptedDelivery()
        try await paired.left.send(.listProjects(requestId: "fresh"))
        try await paired.right.listen()
        XCTAssertEqual(inbox.requests, [.message(.listProjects(requestId: "fresh"))])
    }

    func testRecoveryRefusesDamagedCopiedOlderAndDifferentAccountState() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks)
        let snapshot = try XCTUnwrap(disks.left.profile.load())
        try paired.left.stage(.listProjects(requestId: "newer"))
        let current = try XCTUnwrap(disks.left.profile.load())

        let foreign = try makePeer(paired.relay.client(.left, account: "different-account"), Inbox(),
                                   recovery: disks.left.open())
        await expectRestoreFailure(.differentAccount) { try await foreign.restore() }

        try disks.right.profile.save(current)
        let copied = try makePeer(paired.relay.client(.right), Inbox(), recovery: disks.right.open())
        await expectRestoreFailure(.copied) { try await copied.restore() }

        try disks.left.profile.save(snapshot)
        let older = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open())
        await expectRestoreFailure(.olderState) { try await older.restore() }

        try disks.left.profile.save(Data("damage".utf8))
        let damaged = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open())
        await expectRestoreFailure(.damaged) { try await damaged.restore() }

        let routes = await paired.relay.exchange.routing
        XCTAssertFalse(routes.contains(.links), "Unusable local state must not query or contact the relay")
        XCTAssertNil(foreign.linkedID)
        XCTAssertNil(copied.linkedID)
        XCTAssertNil(older.linkedID)
        XCTAssertNil(damaged.linkedID)
    }

    func testRecoveryRefusesRevokedMacLinkBesideAnExistingPhoneLink() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks)
        let phoneState = PeerTestStorage(url: disks.left.profile.url.deletingLastPathComponent()
            .appendingPathComponent("existing-phone"))
        let phoneBytes = Data("synthetic untouched phone state".utf8)
        try phoneState.save(phoneBytes)
        await paired.relay.exchange.retainPhoneLink()
        try await paired.right.revoke()
        let reopened = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open())
        await expectRestoreFailure(.revoked) { try await reopened.restore() }
        XCTAssertNil(reopened.linkedID)
        XCTAssertEqual(try phoneState.load(), phoneBytes)
        let rows = try await paired.relay.client(.left).links()
        XCTAssertEqual(rows.map(\.linkID), [PeerExchange.phoneID])
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    func testSavedLocalPairReopensOverFreshAuthenticatedSocketsWithoutWeb() async throws {
        let disks = try makeRecoveryDisks(protectWitnesses: true)
        let original = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true,
                                      allowHomeNetworkAfterComparison: true)
        let linkID = try XCTUnwrap(original.left.linkedID)
        let leftBinding = original.relay.client(.left).binding
        let rightBinding = original.relay.client(.right).binding
        original.left.suspendWorkspaceLink()
        original.right.suspendWorkspaceLink()
        var invitationID: UUID?

        // An invitation issued before Off must stay retired even after On.
        let oldHostStore = disks.left.open()
        let stale = try await NativeMacPeerLocalBootstrap.hostSavedPair(binding: leftBinding, recovery: oldHostStore,
            transport: .loopback, isCurrent: { true })
        defer { stale.relay.close() }
        try oldHostStore.change { $0.homeNetworkAllowed = false; $0.homeNetworkConsentGeneration = UUID() }
        try oldHostStore.change { $0.homeNetworkAllowed = true; $0.homeNetworkConsentGeneration = UUID() }
        let guestRetryStore = disks.right.open()
        do {
            let extra = try await NativeMacPeerLocalBootstrap.connectSavedPair(binding: rightBinding,
                recovery: guestRetryStore, transport: .loopback, invitation: stale.invitation, isCurrent: { true })
            extra.close()
            XCTFail("A previously allowed invitation outlived its consent generation")
        } catch {}
        XCTAssertEqual(try oldHostStore.load(binding: leftBinding).paired.linkId, linkID)

        for round in 1...2 {
            let leftStore = disks.left.open(), rightStore = disks.right.open()
            let host = try await NativeMacPeerLocalBootstrap.hostSavedPair(binding: leftBinding, recovery: leftStore,
                                                                         transport: .loopback, isCurrent: { true })
            defer { host.relay.close() }
            XCTAssertNotEqual(host.invitation.challenge, invitationID)
            invitationID = host.invitation.challenge
            let guest = try await NativeMacPeerLocalBootstrap.connectSavedPair(binding: rightBinding, recovery: rightStore,
                transport: .loopback, invitation: host.invitation, isCurrent: { true })
            defer { guest.close() }
            let leftInbox = Inbox(), rightInbox = Inbox()
            let left = try XCTUnwrap(NativeMacPeerLink(enabled: true, relay: host.relay, recovery: leftStore,
                directEnabled: true, host: { leftInbox.requests.append($0) }, controller: { leftInbox.replies.append($0) }))
            let right = try XCTUnwrap(NativeMacPeerLink(enabled: true, relay: guest, recovery: rightStore,
                directEnabled: true, host: { rightInbox.requests.append($0) }, controller: { rightInbox.replies.append($0) }))
            defer { left.suspendWorkspaceLink(); right.suspendWorkspaceLink() }
            let readers = [Task { try? await left.listen() }, Task { try? await right.listen() }]
            defer { readers.forEach { $0.cancel() } }
            async let reopenLeft: Void = left.restore()
            async let reopenRight: Void = right.restore()
            _ = try await (reopenLeft, reopenRight)
            let deadline = ContinuousClock.now + .seconds(4)
            while left.linkedID == nil || right.linkedID == nil {
                guard ContinuousClock.now < deadline else { throw NativeMacPeerLink.Failure.unavailable }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(left.linkedID, linkID)
            XCTAssertEqual(right.linkedID, linkID)
            let leftConsent = NativeMacPeerDirectConsent(owner: left, localName: "Atlas", peerName: "Birch", approvedByPairing: true)
            let rightConsent = NativeMacPeerDirectConsent(owner: right, localName: "Birch", peerName: "Atlas", approvedByPairing: true)
            defer { leftConsent.turnOff(); rightConsent.turnOff() }
            leftConsent.setEnabled(true)
            rightConsent.setEnabled(true)
            leftConsent.connectAutomaticallyIfReady()
            rightConsent.connectAutomaticallyIfReady()
            while !left.canCarryApplication || !right.canCarryApplication {
                guard ContinuousClock.now < deadline else { throw NativeMacPeerLink.Failure.unavailable }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(leftConsent.state, .connected)
            XCTAssertEqual(rightConsent.state, .connected)
            let request = NativeDeviceLinkBody.listProjects(requestId: "nearby-\(round)")
            let response = NativeDeviceLinkBody.projects(requestId: "nearby-\(round)", projects: [])
            try await left.send(request)
            try await right.send(response)
            while rightInbox.requests.isEmpty || leftInbox.replies.isEmpty {
                guard ContinuousClock.now < deadline else { throw NativeMacPeerLink.Failure.unavailable }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(rightInbox.requests, [.message(request)])
            XCTAssertEqual(leftInbox.replies, [response])
            if round == 2 {
                try left.setHomeNetworkAllowed(false)
                XCTAssertFalse(left.canCarryApplication)
                let classicLinks = try await host.relay.links()
                XCTAssertTrue(classicLinks.isEmpty, "Off closes the saved-pair bootstrap as well as Direct")
                XCTAssertEqual(try leftStore.load(binding: leftBinding).homeNetworkAllowed, false)
            }
        }
        let routing = await original.relay.exchange.routing
        XCTAssertEqual(routing, [.offer, .list, .claim, .confirm, .confirm])
    }

    func testDirectDefaultsOffAndOneSidedApprovalCannotConnect() async throws {
        let disks = try makeRecoveryDisks()
        let disabled = try await pair(recovery: disks)
        let (first, second) = try await directSockets()
        defer {
            first.close()
            second.close()
        }
        do {
            try await disabled.left.approveDirect(first)
            XCTFail("Direct routing must be explicitly enabled")
        } catch NativeMacPeerDirectRoute.Failure.unavailable { }
        XCTAssertFalse(disabled.left.isDirectConnected)
        XCTAssertFalse(disabled.right.isDirectConnected)

        let otherDisks = try makeRecoveryDisks()
        let unilateral = try await pair(recovery: otherDisks, directEnabled: true)
        let (approved, unapproved) = try await directSockets()
        defer {
            approved.close()
            unapproved.close()
        }
        do {
            try await unilateral.left.approveDirect(approved)
            XCTFail("One profile cannot approve on behalf of the other")
        } catch { }
        XCTAssertFalse(unilateral.left.isDirectConnected)
        XCTAssertFalse(unilateral.right.isDirectConnected)
        let body = NativeDeviceLinkBody.listProjects(requestId: "after-decline")
        try await unilateral.left.send(body)
        try await unilateral.right.listen()
        XCTAssertEqual(unilateral.inboxB.requests, [.message(body)])
    }

    func testApplicationWriterRefusesARelayThatCanOnlyConfirmEnqueue() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true)
        let request = NativeDeviceLinkBody.listProjects(requestId: "receipt-required")
        let before = await paired.relay.exchange.attempts
        do {
            try await paired.left.send(request, requiringPeerReceipt: true)
            XCTFail("A relay enqueue cannot complete an application send")
        } catch NativeMacPeerLink.Failure.notPaired {}
        let after = await paired.relay.exchange.attempts
        XCTAssertEqual(after, before)
        XCTAssertFalse(paired.left.hasStagedMessage)
        XCTAssertTrue(paired.inboxB.requests.isEmpty)
    }

    func testApplicationWriterWaitsForAnAuthenticatedDirectReceipt() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true)
        try await connectDirect(paired)
        let request = NativeDeviceLinkBody.listProjects(requestId: "direct-receipt")
        try await paired.left.send(request, requiringPeerReceipt: true)
        XCTAssertEqual(paired.inboxB.requests, [.message(request)])
        XCTAssertFalse(paired.left.hasStagedMessage)
    }

    func testClosingMacChatsFencesAQueuedStartWhileThePairStaysConnected() async throws {
        try await checkClosingApplication(queued: .start(runId: UUID().uuidString.lowercased(),
            chatId: UUID().uuidString.lowercased(), projectId: UUID().uuidString.lowercased(),
            mode: .askForApproval, prompt: "This Start must stay here"), revoked: false)
    }

    func testBusyDecisionBeforeStagingIsDefinitelyNotSubmitted() async throws {
        let pair = try await pair(recovery: makeRecoveryDisks(), directEnabled: true)
        try await connectDirect(pair)
        try pair.left.stage(.listProjects(requestId: "existing-request"))
        let decision = NativeDeviceLinkBody.decision(runId: UUID().uuidString.lowercased(),
            approvalId: UUID().uuidString.lowercased(), allow: true)
        do {
            try await pair.left.send(decision, requiringPeerReceipt: true)
            XCTFail("The decision cannot replace the pending frame")
        } catch NativeMacLinkedChatClient.WriteFailure.notSubmitted {
        } catch {
            XCTFail("Rejecting a decision before staging must say that no write was submitted: \(error)")
        }
        XCTAssertTrue(pair.left.hasStagedMessage, "Leave the existing frame for its owner")
        XCTAssertTrue(pair.inboxB.requests.isEmpty, "Neither frame left during this attempt")
    }

    func testReplacingMacChatSessionFencesAQueuedDecision() async throws {
        try await checkClosingApplication(queued: .decision(runId: UUID().uuidString.lowercased(),
            approvalId: UUID().uuidString.lowercased(), allow: true), revoked: true)
    }

    private func checkClosingApplication(queued action: NativeDeviceLinkBody, revoked: Bool) async throws {
        let disks = try makeRecoveryDisks()
        let pair = try await pair(recovery: disks, directEnabled: true)
        try await connectDirect(pair)
        let probe = NativeDeviceLinkBody.listProjects(requestId: "held-probe")
        var sent: [NativeDeviceLinkBody] = []
        var release: CheckedContinuation<Void, Never>?
        let writer = NativeMacApplicationWriter { body, _, _, _, _ in
            if body == probe { await withCheckedContinuation { release = $0 } }
            sent.append(body)
        }
        func session(_ writer: NativeMacApplicationWriter, label: String) throws -> NativeMacApplicationSession {
            let owner = LocalProfileID()
            let fixture = NativeMacLinkedChatProofFixture(name: "Cedar Mac", profileID: owner)
            let storage = PeerTestStorage(url: disks.left.profile.url.deletingLastPathComponent().appendingPathComponent(label))
            return try XCTUnwrap(NativeMacApplicationSession(peer: pair.left, host: .init(storage: storage),
                owner: owner, peerName: "Juniper Mac", projects: fixture.projects, models: fixture.models,
                library: fixture.library, start: fixture.start, writer: writer, report: { XCTFail("\($0)") }))
        }
        let original = try session(writer, label: "first-application")
        let inFlight = Task { try await writer.submit(probe, hostDelivery: nil) }
        try await waitForApplicationTest { release != nil }
        let pending = Task { try await writer.submit(action, hostDelivery: nil) }
        do { try await waitForApplicationTest { writer.queued == 2 } }
        catch { release?.resume(); throw error }
        original.close(revoked: revoked)
        XCTAssertTrue(pair.left.canCarryApplication)
        release?.resume()
        _ = await inFlight.result
        if case .success = await pending.result { XCTFail("A closed writer sent a queued chat action") }
        XCTAssertEqual(sent, [probe])

        let fresh = NativeMacApplicationWriter { body, _, _, _, _ in sent.append(body) }
        let replacement = try session(fresh, label: "next-application")
        defer { replacement.close() }
        let freshProbe = NativeDeviceLinkBody.listProjects(requestId: "fresh-probe")
        try await fresh.submit(freshProbe, hostDelivery: nil)
        XCTAssertEqual(sent.last, freshProbe)
    }

    func testAcknowledgedRunEventsSurviveReopeningTheControllerBeforeConsumption() async throws {
        typealias Body = NativeDeviceLinkBody
        let disks = try makeRecoveryDisks()
        var pair = try await pair(recovery: disks, directEnabled: true)
        try await connectDirect(pair)
        let owner = LocalProfileID()
        let fixture = NativeMacLinkedChatProofFixture(name: "Cedar Mac", profileID: owner)
        let storage = PeerTestStorage(url: disks.left.profile.url.deletingLastPathComponent()
            .appendingPathComponent("application"))
        let project = NativeLinkedCatalogMessage.Project(projectID: String(repeating: "p", count: 43),
            legacyProjectID: UUID().uuidString.lowercased(), name: "Paper")
        let version = NativeLinkedCatalogMessage.Version(epoch: UUID().uuidString.lowercased(), revision: 1)
        var writes: [Body] = []
        let binding = pair.relay.client(.left).binding
        var inspectCompletionRefresh = false
        var inspectedCompletionRefresh = false
        var checkpointAtRefresh: Body.FinishReason?

        func attach(to peer: NativeMacPeerLink) throws -> NativeMacApplicationSession {
            let writer = NativeMacApplicationWriter { body, _, _, _, _ in
                writes.append(body)
                if case .start = body { try await peer.send(body, requiringPeerReceipt: true) }
                if case .catalog(.list) = body, inspectCompletionRefresh {
                    let reader = disks.left.open()
                    _ = try reader.load(binding: binding)
                    checkpointAtRefresh = try reader.controllerInbox(owner: owner).checkpoint.activeRun?.finish
                    inspectedCompletionRefresh = true
                    peer.disconnectDirect()
                }
            }
            return try XCTUnwrap(NativeMacApplicationSession(peer: peer, host: .init(storage: storage),
                owner: owner, peerName: "Juniper Mac", projects: fixture.projects, models: fixture.models,
                library: fixture.library, start: fixture.start, writer: writer, report: { XCTFail("\($0)") }))
        }

        func discover(_ application: NativeMacApplicationSession) async throws {
            try await application.client.reconnected()
            guard case .listProjects(let probe) = try XCTUnwrap(writes.last) else {
                return XCTFail("Expected the catalog capability probe")
            }
            try await application.client.receive(.catalogOffer(requestId: probe, projects: [],
                features: ["models", NativeDeviceLinkWire.catalogFeature]))
            guard case .catalog(.list(let request, _, 0)) = try XCTUnwrap(writes.last) else {
                return XCTFail("Expected the catalog request")
            }
            try await application.client.receive(.catalog(.page(.init(requestID: request,
                hostID: String(repeating: "m", count: 43), version: version, page: 0, last: true,
                projects: [project], chats: []))))
        }

        let original = try attach(to: pair.left)
        try await discover(original)
        try await original.client.startNewChat(projectID: project.projectID, prompt: "Keep this turn")
        let runID = try XCTUnwrap(original.client.activeRun?.id)
        original.client.disconnected() // Pause the application consumer while the direct carrier stays open.
        let events: [Body] = [
            .started(runId: runID),
            .reply(runId: runID, text: "paper "),
            .reply(runId: runID, text: "paper "),
            .finished(runId: runID, reason: .complete),
        ]
        for event in events { try await pair.right.send(event, requiringPeerReceipt: true) }
        XCTAssertFalse(pair.right.hasStagedMessage, "All four receipts reached the sender")
        XCTAssertEqual(original.client.activeRun?.reply, "")
        original.close()
        pair.left.disconnectDirect()

        pair.left = try makePeer(pair.relay.client(.left), Inbox(), recovery: disks.left.open(), directEnabled: true)
        try await pair.left.restore()
        try await exchangeSessions(pair)
        try await connectDirect(pair)
        let reopened = try attach(to: pair.left)
        defer { reopened.close() }
        try await discover(reopened)
        inspectCompletionRefresh = true
        reopened.refresh()
        let deadline = ContinuousClock.now + .seconds(2)
        while !inspectedCompletionRefresh, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reopened.client.activeRun?.id, runID)
        XCTAssertEqual(reopened.client.activeRun?.reply, "paper paper ")
        XCTAssertEqual(reopened.client.activeRun?.finish, .complete)
        XCTAssertTrue(inspectedCompletionRefresh)
        XCTAssertEqual(checkpointAtRefresh, .complete, "A route loss during catalog refresh must not roll back an accepted Finish")
        XCTAssertEqual(writes.filter { if case .start = $0 { true } else { false } }.count, 1)
    }

    private func waitForApplicationTest(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw NativeMacPeerLink.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testExpiredApplicationRequestOnDirectOnlyCannotAcknowledgeDelivery() async throws {
        var receiverTime = PeerFixture.now
        let paired = try await pair(recovery: makeRecoveryDisks(), directEnabled: true, rightNow: { receiverTime })
        try await connectDirect(paired)
        receiverTime = receiverTime.addingTimeInterval(121)

        let request = NativeDeviceLinkBody.listProjects(requestId: "expired-direct-receipt")
        let write = Task { try await paired.left.send(request, requiringPeerReceipt: true) }
        defer { write.cancel() }
        let deadline = ContinuousClock.now + .seconds(4)
        while paired.right.directDeliveryCount == 0, paired.left.directFallbackCount == 0 {
            guard ContinuousClock.now < deadline else { return XCTFail("The peer did not settle the expired frame") }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(paired.inboxB.requests.isEmpty)
        if paired.right.directDeliveryCount > 0 {
            try await write.value
            return XCTFail("An expired request was acknowledged without reaching the host")
        }
        write.cancel()
        do {
            try await write.value
            XCTFail("A discarded request must not complete the application write")
        } catch is CancellationError {}
        XCTAssertTrue(paired.left.hasStagedMessage)
    }

    func testDirectCatalogBothWaysThenRelayFallbackUsesSamePairingAndCounters() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true)
        XCTAssertNotNil(try disks.left.profile.load())
        XCTAssertNotNil(try disks.right.profile.load())
        let attemptsBefore = await paired.relay.exchange.attempts
        let routingBefore = await paired.relay.exchange.routing
        try await connectDirect(paired)
        XCTAssertTrue(paired.left.isDirectConnected)
        XCTAssertTrue(paired.right.isDirectConnected)

        let request = NativeDeviceLinkBody.listProjects(requestId: "direct")
        let reply = NativeDeviceLinkBody.projects(requestId: "direct", projects: [.init(id: "project", name: "Paper")])
        try await paired.left.send(request)
        try await paired.right.send(reply)
        XCTAssertEqual(paired.inboxB.requests, [.message(request)])
        XCTAssertEqual(paired.inboxA.replies, [reply])
        let attemptsAfterDirect = await paired.relay.exchange.attempts
        XCTAssertEqual(attemptsAfterDirect, attemptsBefore)
        XCTAssertEqual(paired.left.linkedID, PeerExchange.linkID)
        XCTAssertEqual(paired.right.linkedID, PeerExchange.linkID)

        paired.left.disconnectDirect()
        XCTAssertFalse(paired.left.isDirectConnected)
        let disconnectDeadline = ContinuousClock.now + .seconds(2)
        while paired.right.isDirectConnected, ContinuousClock.now < disconnectDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(paired.right.isDirectConnected)
        XCTAssertEqual(paired.left.linkedID, PeerExchange.linkID)
        XCTAssertEqual(paired.right.linkedID, PeerExchange.linkID)
        // Recovery records remain present; traffic may update their counters.
        XCTAssertNotNil(try disks.left.profile.load())
        XCTAssertNotNil(try disks.right.profile.load())
        let fallbackRequest = NativeDeviceLinkBody.listProjects(requestId: "relay-after-direct")
        let fallbackReply = NativeDeviceLinkBody.projects(requestId: "relay-after-direct", projects: [])
        try await paired.right.send(fallbackReply)
        try await paired.left.listen()
        try await paired.left.send(fallbackRequest)
        try await paired.right.listen()
        XCTAssertEqual(paired.inboxB.requests, [.message(request), .message(fallbackRequest)])
        XCTAssertEqual(paired.inboxA.replies, [reply, fallbackReply])
        let attemptsAfterFallback = await paired.relay.exchange.attempts
        let routingAfter = await paired.relay.exchange.routing
        XCTAssertEqual(attemptsAfterFallback.count, attemptsBefore.count + 2)
        XCTAssertEqual(routingAfter, routingBefore)
    }

    func testDirectRejectsDifferentAuthenticatedPair() async throws {
        let first = try await pair(recovery: makeRecoveryDisks(), directEnabled: true)
        let second = try await pair(recovery: makeRecoveryDisks(), directEnabled: true)
        let (leftSocket, rightSocket) = try await directSockets()
        async let firstAccepted = directApprovalSucceeded(first.left, leftSocket)
        async let secondAccepted = directApprovalSucceeded(second.right, rightSocket)
        let results = await (firstAccepted, secondAccepted)
        XCTAssertFalse(results.0)
        XCTAssertFalse(results.1)
        XCTAssertFalse(first.left.isDirectConnected)
        XCTAssertFalse(second.right.isDirectConnected)
        XCTAssertEqual(first.left.linkedID, PeerExchange.linkID)
        XCTAssertEqual(second.right.linkedID, PeerExchange.linkID)
        XCTAssertEqual(first.inboxA.requests, [])
        XCTAssertEqual(second.inboxB.requests, [])
        leftSocket.close()
        rightSocket.close()
    }

    func testDirectRefusesChangedConsentAddressContext() async throws {
        let paired = try await pair(recovery: makeRecoveryDisks(), directEnabled: true)
        let (leftSocket, rightSocket) = try await directSockets()
        defer { leftSocket.close(); rightSocket.close() }
        async let leftAccepted = directApprovalSucceeded(paired.left, leftSocket,
                                                         consentContext: Data("approved-address".utf8))
        async let rightAccepted = directApprovalSucceeded(paired.right, rightSocket,
                                                          consentContext: Data("changed-address".utf8))
        let accepted = await (leftAccepted, rightAccepted)
        XCTAssertFalse(accepted.0)
        XCTAssertFalse(accepted.1)
        XCTAssertFalse(paired.left.isDirectConnected)
        XCTAssertFalse(paired.right.isDirectConnected)
        let body = NativeDeviceLinkBody.listProjects(requestId: "after-address-refusal")
        try await paired.left.send(body)
        try await paired.right.listen()
        XCTAssertEqual(paired.inboxB.requests, [.message(body)])
    }

    func testLostDirectReceiptFallsBackWithExactFrameAndOneDispatch() async throws {
        let paired = try await pair(recovery: makeRecoveryDisks(), directEnabled: true)
        try await connectDirect(paired)
        let right = paired.right
        paired.inboxB.afterRequest = { [weak right] in right?.disconnectDirect() }

        let original = NativeDeviceLinkBody.listProjects(requestId: "receipt-lost")
        let attemptsBefore = await paired.relay.exchange.attempts.count
        try await paired.left.send(original)
        XCTAssertEqual(paired.inboxB.requests, [.message(original)])
        XCTAssertFalse(paired.left.hasStagedMessage)
        XCTAssertEqual(paired.left.directFallbackCount, 1)
        let attemptsAfter = await paired.relay.exchange.attempts
        XCTAssertEqual(attemptsAfter.count, attemptsBefore + 1)
        let fallback = try XCTUnwrap(attemptsAfter.last)
        try await paired.right.listen()
        try await paired.right.receive(.frame(id: "repeated-fallback", linkID: PeerExchange.linkID, frame: fallback))
        XCTAssertEqual(paired.inboxB.requests, [.message(original)])
        XCTAssertEqual(paired.right.directDeliveryCount, 1)
        XCTAssertEqual(paired.right.relayDeliveryCount, 0)
        XCTAssertEqual(paired.right.duplicateDeliveryCount, 2)

        paired.inboxB.afterRequest = nil
        let fresh = NativeDeviceLinkBody.listProjects(requestId: "after-fallback")
        try await paired.left.send(fresh)
        try await paired.right.listen()
        XCTAssertEqual(paired.inboxB.requests, [.message(original), .message(fresh)])
        XCTAssertEqual(paired.right.relayDeliveryCount, 1)
    }

    func testRefusedFallbackPreservesAmbiguousPendingAcrossRestart() async throws {
        let disks = try makeRecoveryDisks()
        var paired = try await pair(recovery: disks, directEnabled: true)
        try await connectDirect(paired)
        let right = paired.right
        paired.inboxB.afterRequest = { [weak right] in right?.disconnectDirect() }
        await paired.relay.exchange.refuseNextSend()
        let original = NativeDeviceLinkBody.listProjects(requestId: "direct-received-relay-refused")
        do {
            try await paired.left.send(original)
            XCTFail("The relay refused the fallback")
        } catch let error as NativeDeviceLinkRelayError {
            XCTAssertEqual(error, .http(status: 429, code: nil))
        }
        XCTAssertTrue(paired.left.hasInterruptedDelivery)
        XCTAssertEqual(paired.inboxB.requests, [.message(original)])
        paired.inboxB.afterRequest = nil

        paired.left = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open(), directEnabled: true)
        try await paired.left.restore()
        try await exchangeSessions(paired)
        await expectRestoreFailure(.interruptedSend) { try await paired.left.sendPending() }
        XCTAssertTrue(paired.left.hasStagedMessage)
        XCTAssertEqual(paired.inboxB.requests, [.message(original)])
        try paired.left.discardInterruptedDelivery()
        let fresh = NativeDeviceLinkBody.listProjects(requestId: "after-recovery")
        try await paired.left.send(fresh)
        try await paired.right.listen()
        XCTAssertEqual(paired.inboxB.requests, [.message(original), .message(fresh)])
    }

    func testLostFallbackReceiptRetriesIdenticalFrameInSameSession() async throws {
        let paired = try await pair(recovery: makeRecoveryDisks(), directEnabled: true)
        try await connectDirect(paired)
        let right = paired.right
        paired.inboxB.afterRequest = { [weak right] in right?.disconnectDirect() }
        await paired.relay.exchange.interruptNextSendAfterAccepting()
        let original = NativeDeviceLinkBody.listProjects(requestId: "both-receipts-lost")
        do {
            try await paired.left.send(original)
            XCTFail("The relay receipt was interrupted")
        } catch let error as NativeDeviceLinkRelayError {
            XCTAssertEqual(error, .streamInterrupted)
        }
        XCTAssertTrue(paired.left.hasInterruptedDelivery)
        paired.inboxB.afterRequest = nil
        try await paired.left.sendPending()
        let attempts = await paired.relay.exchange.attempts
        XCTAssertEqual(attempts.suffix(2).first, attempts.last)
        try await paired.right.listen()
        XCTAssertEqual(paired.inboxB.requests, [.message(original)])
        XCTAssertEqual(paired.right.duplicateDeliveryCount, 2)
        XCTAssertFalse(paired.left.hasStagedMessage)
    }

    func testCancelledDirectWriteRetainsPendingUntilExplicitSameSessionRetry() async throws {
        let paired = try await pair(recovery: makeRecoveryDisks(), directEnabled: true)
        try await connectDirect(paired)
        let right = paired.right
        var sending: Task<Void, any Error>?
        paired.inboxB.afterRequest = {
            sending?.cancel()
            right.disconnectDirect()
        }
        let before = await paired.relay.exchange.attempts.count
        let original = NativeDeviceLinkBody.listProjects(requestId: "cancelled-direct")
        let task = Task { try await paired.left.send(original) }
        sending = task
        do {
            try await task.value
            XCTFail("Cancellation must not automatically start a relay send")
        } catch is CancellationError { }
        let after = await paired.relay.exchange.attempts.count
        XCTAssertEqual(after, before)
        XCTAssertTrue(paired.left.hasInterruptedDelivery)
        paired.inboxB.afterRequest = nil
        try await paired.left.sendPending()
        try await paired.right.listen()
        XCTAssertEqual(paired.inboxB.requests, [.message(original)])
        XCTAssertFalse(paired.left.hasStagedMessage)
    }

    func testCancelledApplicationWriteCannotRetryOverClassic() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true)
        try await connectDirect(paired)
        let right = paired.right
        var sending: Task<Void, any Error>?
        paired.inboxB.afterRequest = {
            sending?.cancel()
            right.disconnectDirect()
        }
        let body = NativeDeviceLinkBody.listProjects(requestId: "cancelled-application")
        let task = Task { try await paired.left.send(body, requiringPeerReceipt: true) }
        sending = task
        do {
            try await task.value
            XCTFail("The receipt wait should be cancelled")
        } catch is CancellationError { }
        paired.inboxB.afterRequest = nil
        XCTAssertTrue(paired.left.hasInterruptedDelivery)
        let saved = try disks.left.open().load(binding: paired.relay.client(.left).binding)
        XCTAssertEqual(saved.pending?.requiresPeerReceipt, true)

        let attempts = await paired.relay.exchange.attempts.count
        do {
            try await paired.left.sendPending()
            XCTFail("A Classic relay enqueue cannot settle this staged write")
        } catch let error as NativeMacPeerLink.Failure {
            XCTAssertEqual(error, .notPaired)
        }
        let afterRetry = await paired.relay.exchange.attempts.count
        XCTAssertEqual(afterRetry, attempts)
        XCTAssertTrue(paired.left.hasStagedMessage)
        XCTAssertEqual(paired.inboxB.requests, [.message(body)])
    }

    func testDirectConsentEndsWhenTheSavedPeerStartsAFreshSession() async throws {
        let disks = try makeRecoveryDisks()
        var paired = try await pair(recovery: disks, directEnabled: true)
        let previous = paired.left
        try await connectDirect(paired)
        XCTAssertTrue(paired.right.isDirectConnected)

        let newInbox = Inbox()
        paired.left = try makePeer(paired.relay.client(.left), newInbox, recovery: disks.left.open(), directEnabled: true)
        try await paired.left.restore()
        try await exchangeSessions(paired)
        XCTAssertFalse(paired.left.isDirectConnected)
        XCTAssertFalse(paired.right.isDirectConnected)
        let response = NativeDeviceLinkBody.projects(requestId: "new-session", projects: [])
        try await paired.right.send(response)
        try await paired.left.listen()
        XCTAssertEqual(newInbox.replies, [response])
        XCTAssertEqual(previous.linkedID, PeerExchange.linkID)
        XCTAssertEqual(paired.left.linkedID, PeerExchange.linkID)
        let actions = await paired.relay.exchange.routing
        XCTAssertEqual(actions, [.offer, .list, .claim, .confirm, .confirm, .links])
    }

    func testDirectSignalsIgnoreReplayAndPreviousSession() async throws {
        let disks = try makeRecoveryDisks()
        var paired = try await pair(recovery: disks, directEnabled: true)
        var signals: [NativeMacPeerDirectSignal] = []
        paired.right.onDirectSignal = { signals.append($0) }
        let signal = NativeMacPeerDirectSignal(.ask, requestID: UUID())
        try await paired.left.sendDirectSignal(signal)
        let frames = await paired.relay.exchange.attempts
        let oldFrame = try XCTUnwrap(frames.last)
        try await paired.right.listen()
        try await paired.right.receive(.frame(id: "replayed-signal", linkID: PeerExchange.linkID, frame: oldFrame))
        XCTAssertEqual(signals, [signal])

        paired.left = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open(), directEnabled: true)
        try await paired.left.restore()
        try await exchangeSessions(paired)
        try await paired.right.receive(.frame(id: "old-session-signal", linkID: PeerExchange.linkID, frame: oldFrame))
        XCTAssertEqual(signals, [signal])
        let fresh = NativeMacPeerDirectSignal(.ask, requestID: UUID())
        try await paired.left.sendDirectSignal(fresh)
        try await paired.right.listen()
        XCTAssertEqual(signals, [signal, fresh])
    }

    func testUnpairEndsDirectAndFencesBothSavedProfiles() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true)
        try await connectDirect(paired)
        try await paired.left.revoke()
        XCTAssertNil(paired.left.linkedID)
        XCTAssertFalse(paired.left.isDirectConnected)
        try await paired.right.listen()
        XCTAssertNil(paired.right.linkedID)
        XCTAssertFalse(paired.right.isDirectConnected)
        let restoredLeft = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open(), directEnabled: true)
        let restoredRight = try makePeer(paired.relay.client(.right), Inbox(), recovery: disks.right.open(), directEnabled: true)
        await expectRestoreFailure(.revoked) { try await restoredLeft.restore() }
        await expectRestoreFailure(.revoked) { try await restoredRight.restore() }
    }

    func testTurningOffDuringWebVoteRejectsLateApproval() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true)
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = DeferredWebApproval(binding: paired.relay.client(.right).binding,
                                        installationID: disks.right.installation, hold: .approve)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        // A subsequent message on the same socket also proves the first ticket arrived.
        try await paired.left.send(.listProjects(requestId: "ticket-arrived"))

        let approval = Task { try await paired.right.approveWebFallback() }
        try await right.waitForHeldResponse()
        paired.right.suspendWorkspaceLink()
        await right.release(as: .active)
        do {
            try await approval.value
            XCTFail("A late approval completed after Off")
        } catch NativeMacPeerLink.Failure.notPaired {}
        XCTAssertFalse(paired.right.canCarryApplication)
        let readsAfterOff = await right.statusRequests
        XCTAssertEqual(readsAfterOff, 0)
        paired.left.suspendWorkspaceLink()
    }

    func testExplicitlyRetiringAnUncertainOldHostDeliveryCannotResendItsBodyAfterReopen() async throws {
        let disks = try makeRecoveryDisks()
        var paired = try await pair(recovery: disks, directEnabled: true)
        let binding = paired.relay.client(.left).binding
        let delivery: UInt64 = 42
        let interrupted = NativeDeviceLinkBody.reply(runId: UUID().uuidString.lowercased(), text: "Unconfirmed old reply")
        let encoded = try interrupted.json()
        paired.left.suspendWorkspaceLink()
        let interruptedStore = disks.left.open()
        let record = try interruptedStore.load(binding: binding)
        let oldFrom = NativeMacPeerSessionWire.Epoch(generation: record.generation,
            challenge: NativeDeviceLinkCrypto.base64url(Data(repeating: 33, count: 32)))
        let oldTo = try XCTUnwrap(record.peerEpoch)
        try interruptedStore.change {
            $0.pending = .init(body: encoded, mayHaveBeenSent: true, attempt: .init(
                digest: Data(repeating: 51, count: 32), from: oldFrom, to: oldTo, firstAttemptAt: PeerFixture.now),
                requiresPeerReceipt: true, hostDelivery: delivery)
        }

        paired.left = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open(), directEnabled: true)
        try await paired.left.restore()
        try await exchangeSessions(paired)
        XCTAssertEqual(paired.left.linkedID, PeerExchange.linkID)
        XCTAssertTrue(paired.left.hasInterruptedDelivery)
        do {
            try await paired.left.sendHostApplication(interrupted, delivery: delivery, isAuthorized: { false })
            XCTFail("A withdrawn host body must await retirement and cannot be sent")
        } catch NativeDeviceLinkRelayError.streamInterrupted {}
        XCTAssertTrue(paired.left.hasInterruptedDelivery)
        XCTAssertTrue(paired.left.canDiscardInterruptedDelivery)
        let stillPending = try disks.left.open().load(binding: binding)
        XCTAssertEqual(stillPending.pending?.hostDelivery, delivery)
        XCTAssertEqual(stillPending.pending?.body, encoded)
        try paired.left.discardInterruptedDelivery()

        // The host and peer have separate durable records. Simulate stopping
        // after retiring the peer attempt but before the host outbox advances.
        paired.left.suspendWorkspaceLink()
        paired.left = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open(), directEnabled: true)
        try await paired.left.restore()
        try await exchangeSessions(paired)
        try await connectDirect(paired)
        let repliesBefore = paired.inboxB.replies.count
        do { try await paired.left.sendHostApplication(interrupted, delivery: delivery) }
        catch { XCTAssertFalse(paired.left.hasStagedMessage) }
        XCTAssertEqual(paired.inboxB.replies.count, repliesBefore, "The original outbox item must not go out under the new epoch")
        let next = NativeDeviceLinkBody.reply(runId: UUID().uuidString.lowercased(), text: "A later reply")
        try await paired.left.sendHostApplication(next, delivery: delivery + 1)
        XCTAssertEqual(Array(paired.inboxB.replies.dropFirst(repliesBefore)), [next])
        let stored = try disks.left.open().load(binding: binding)
        XCTAssertEqual(stored.lastHostDelivery, delivery + 1, "Only the confirmed later frame earns a receipt")
    }

    func testDisconnectingOnlyDirectDuringWebVoteLeavesTheSavedPairAndRefusesActivation() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true)
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = DeferredWebApproval(binding: paired.relay.client(.right).binding,
                                        installationID: disks.right.installation, hold: .approve)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        try await paired.left.send(.listProjects(requestId: "ticket-arrived"))
        let approval = Task { try await paired.right.approveWebFallback() }
        try await right.waitForHeldResponse()
        paired.right.disconnectDirect()
        XCTAssertEqual(paired.right.linkedID, PeerExchange.linkID)
        await right.release(as: .active)
        do {
            try await approval.value
            XCTFail("The obsolete Direct route must not approve Web")
        } catch NativeMacPeerLink.Failure.notPaired {}
        XCTAssertEqual(paired.right.linkedID, PeerExchange.linkID)
        XCTAssertNotEqual(paired.right.webFallbackDisplayState, .active)
        XCTAssertFalse(paired.right.canCarryApplication)
        let saved = try disks.right.open().load(binding: paired.relay.client(.right).binding)
        XCTAssertNotEqual(saved.webEnrollment, .active, "Do not persist a late vote after losing its Direct approval")
        paired.left.suspendWorkspaceLink()
        paired.right.suspendWorkspaceLink()
    }

    func testHomeOffAfterLostVoteAnswerPreventsWebActivationAcrossRestart() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true,
                                    allowHomeNetworkAfterComparison: true)
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = DeferredWebApproval(binding: paired.relay.client(.right).binding,
                                        installationID: disks.right.installation, hold: .approve)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        try await paired.left.send(.listProjects(requestId: "ticket-arrived"))
        let vote = Task { try await paired.right.approveWebFallback() }
        try await right.waitForHeldResponse()
        await right.loseVoteAnswerAfterServerActivates()
        do {
            try await vote.value
            XCTFail("The final vote answer was withheld")
        } catch NativeDeviceLinkRelayError.transportUnavailable {}
        let statusReadsBeforeOff = await right.statusRequests
        try paired.right.setHomeNetworkAllowed(false)
        XCTAssertEqual(paired.right.homeNetworkPreference, false)
        paired.right.suspendWorkspaceLink()
        paired.left.suspendWorkspaceLink()

        let classic = paired.relay.client(.right, classicAvailable: false)
        let reopened = try makePeer(classic, Inbox(), recovery: disks.right.open(), directEnabled: true)
        defer { reopened.suspendWorkspaceLink() }
        try reopened.configureWebFallback(right)
        do {
            try await reopened.restore()
            XCTFail("Home Off withdrew the pending vote before Web came up")
        } catch NativeDeviceLinkRelayError.transportUnavailable {}
        let saved = try disks.right.open().load(binding: right.binding)
        XCTAssertEqual(saved.paired.linkId, PeerExchange.linkID)
        XCTAssertEqual(saved.homeNetworkAllowed, false)
        XCTAssertNotEqual(saved.webEnrollment, .active)
        let statusReads = await right.statusRequests
        let sends = await right.sentLinks
        XCTAssertEqual(statusReads, statusReadsBeforeOff, "Do not revive the canceled pending vote")
        XCTAssertTrue(sends.isEmpty)
    }

    func testWebOnlyReopenChecksTheServerAfterLosingTheLastVoteAnswer() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true)
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = DeferredWebApproval(binding: paired.relay.client(.right).binding,
                                        installationID: disks.right.installation, hold: .approve)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        try await paired.left.send(.listProjects(requestId: "ticket-arrived"))
        let vote = Task { try await paired.right.approveWebFallback() }
        try await right.waitForHeldResponse()
        await right.loseVoteAnswerAfterServerActivates()
        do {
            try await vote.value
            XCTFail("The vote answer should be lost")
        } catch NativeDeviceLinkRelayError.transportUnavailable {}
        XCTAssertEqual(try disks.right.open().load(binding: right.binding).webEnrollment, .pending)
        paired.left.suspendWorkspaceLink()
        paired.right.suspendWorkspaceLink()

        let classic = paired.relay.client(.right, classicAvailable: false)
        let reopened = try makePeer(classic, Inbox(), recovery: disks.right.open(), directEnabled: true)
        defer { reopened.suspendWorkspaceLink() }
        try reopened.configureWebFallback(right)
        try await reopened.restore()
        XCTAssertEqual(try disks.right.open().load(binding: right.binding).webEnrollment, .active)
        let statusReads = await right.statusRequests
        let sentLinks = await right.sentLinks
        XCTAssertGreaterThanOrEqual(statusReads, 1)
        XCTAssertEqual(sentLinks.first, PeerExchange.linkID, "The saved link sends only its normal authenticated Web hello")
        XCTAssertNil(reopened.linkedID, "An active Web route does not replace the peer's fresh session proof")
    }

    func testLosingDirectAfterAPendingVoteReplyCannotRestoreALaterServerActivation() async throws {
        try await assertDirectClosureCancelsPendingVote(failFirstSave: false)
    }

    func testFailedFirstSaveOnDirectClosureCannotRestoreALaterServerActivation() async throws {
        try await assertDirectClosureCancelsPendingVote(failFirstSave: true)
    }

    private func assertDirectClosureCancelsPendingVote(failFirstSave: Bool) async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true)
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = DeferredWebApproval(binding: paired.relay.client(.right).binding,
                                        installationID: disks.right.installation, hold: .approve)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        try await paired.left.send(.listProjects(requestId: "ticket-arrived"))
        let vote = Task { try await paired.right.approveWebFallback() }
        try await right.waitForHeldResponse()
        await right.release(as: .pending(expiresAt: PeerFixture.now.addingTimeInterval(3_600)))
        try await vote.value
        if failFirstSave { disks.right.witness.failNextSave() }
        paired.right.disconnectDirect()
        paired.right.suspendWorkspaceLink()
        paired.left.suspendWorkspaceLink()
        await right.recordServerActivation()

        let classic = paired.relay.client(.right, classicAvailable: false)
        let reopened = try makePeer(classic, Inbox(), recovery: disks.right.open(), directEnabled: true)
        defer { reopened.suspendWorkspaceLink() }
        try reopened.configureWebFallback(right)
        do {
            try await reopened.restore()
            XCTFail("A pending local vote lost its Direct authorization before activation")
        } catch NativeDeviceLinkRelayError.transportUnavailable {}
        let saved = try disks.right.open().load(binding: right.binding)
        XCTAssertNotEqual(saved.webEnrollment, .active)
        XCTAssertEqual(saved.webVoteInvalidated, true)
        let sends = await right.sentLinks
        XCTAssertTrue(sends.isEmpty)
    }

    func testWebOffDuringItsVoteKeepsDirectAndFencesTheLateResult() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true,
                                    allowHomeNetworkAfterComparison: true)
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = DeferredWebApproval(binding: paired.relay.client(.right).binding,
                                        installationID: disks.right.installation, hold: .approve)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        try await paired.left.send(.listProjects(requestId: "ticket-arrived"))
        let vote = Task { try await paired.right.approveWebFallback() }
        try await right.waitForHeldResponse()
        try paired.right.setFusionWebAllowed(false)
        XCTAssertTrue(paired.right.isDirectConnected)
        await right.release(as: .active)
        do {
            try await vote.value
            XCTFail("A late vote must not turn the disabled Web option on")
        } catch NativeMacPeerLink.Failure.notPaired {}
        XCTAssertEqual(paired.right.webFallbackDisplayState, .off)
        let saved = try disks.right.open().load(binding: right.binding)
        XCTAssertEqual(saved.fusionWebAllowed, false)
        XCTAssertNotEqual(saved.webEnrollment, .active)
        paired.left.suspendWorkspaceLink()
        paired.right.suspendWorkspaceLink()
    }

    func testPeerWebOffIsObservedDuringOutstandingReceive() async throws {
        let disks = try makeRecoveryDisks()
        let (paired, service) = try await prepareSharedWebPause(disks)
        defer {
            paired.left.suspendWorkspaceLink()
            paired.right.suspendWorkspaceLink()
            Task { await service.releaseOutstandingReplies() }
        }
        await service.holdRightReplies()
        paired.left.disconnectDirect()
        paired.right.disconnectDirect()
        try await waitForWebPauseCondition { await service.isReceiving(.right) }
        XCTAssertTrue(paired.right.canCarryApplication)

        try paired.left.setFusionWebAllowed(false)
        try await paired.left.retryFusionWebPause()
        paired.right.setApplicationHandlers(host: nil, controller: nil)
        paired.right.pollApplicationPresence()
        try await waitForWebPauseCondition { await service.refusedSend(.right) }
        let deadline = ContinuousClock.now + .milliseconds(700)
        while paired.right.canCarryApplication && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(paired.right.canCarryApplication, "A known pause must not wait for the outstanding receive or heartbeat timeout")
        XCTAssertEqual(paired.right.linkedID, PeerExchange.linkID)
        try await waitForWebPauseCondition { await service.isCheckingRightPause }
        await service.releaseRightReceive()
        try await waitForWebPauseCondition { !(await service.isReceiving(.right)) }
        await Task.yield()
        XCTAssertFalse(paired.right.canCarryApplication, "A receive started before Off must not reopen sharing")
        await service.releaseOutstandingReplies()
        try await waitForWebPauseCondition { paired.right.webFallbackDisplayState == .pausedByOtherMac }
        XCTAssertFalse(paired.right.canCarryApplication)
    }

    func testUnsavedWebOffRemainsOffAndRetryPersistsTheChoice() async throws {
        let disks = try makeRecoveryDisks()
        let (paired, service) = try await prepareSharedWebPause(disks)
        defer {
            paired.left.suspendWorkspaceLink()
            paired.right.suspendWorkspaceLink()
        }
        paired.left.disconnectDirect()
        paired.right.disconnectDirect()
        disks.left.witness.failNextSave()
        XCTAssertThrowsError(try paired.left.setFusionWebAllowed(false))
        XCTAssertFalse(paired.left.canCarryApplication)
        XCTAssertEqual(paired.left.fusionWebPreference, false, "The switch must show Off immediately")
        XCTAssertEqual(paired.left.webFallbackDisplayState.rawValue, "offNotSaved")
        XCTAssertTrue(try disks.left.open().load(binding: paired.relay.client(.left).binding).fusionWebAllowed == true)
        let beforeRetry = await service.view(.left)
        XCTAssertFalse(beforeRetry.local.paused)

        disks.left.witness.failNextSave()
        do {
            try await paired.left.retryFusionWebPause()
            XCTFail("A second failed protected save reported success")
        } catch NativeMacPeerRecoveryFailure.unavailable {}
        XCTAssertEqual(paired.left.fusionWebPreference, false)
        XCTAssertEqual(paired.left.webFallbackDisplayState, .offNotSaved)
        let afterFailedRetry = await service.view(.left)
        XCTAssertEqual(afterFailedRetry, beforeRetry)

        try await paired.left.retryFusionWebPause()
        let saved = try disks.left.open().load(binding: paired.relay.client(.left).binding)
        XCTAssertEqual(saved.fusionWebAllowed, false)
        XCTAssertEqual(saved.webPauseConfirmedPaused, true)
        XCTAssertEqual(paired.left.webFallbackDisplayState, .off)
    }

    func testUnsavedHomeNetworkOffRemainsOffUntilRetrySavesIt() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, allowHomeNetworkAfterComparison: true)
        defer {
            paired.left.suspendWorkspaceLink()
            paired.right.suspendWorkspaceLink()
        }
        try await connectDirect(paired)
        disks.left.witness.failNextSave()
        XCTAssertThrowsError(try paired.left.setHomeNetworkAllowed(false))
        XCTAssertFalse(paired.left.isDirectConnected)
        XCTAssertFalse(paired.left.canCarryApplication)
        XCTAssertEqual(paired.left.homeNetworkPreference, false, "The switch must show Off immediately")
        XCTAssertEqual(try disks.left.open().load(binding: paired.relay.client(.left).binding).homeNetworkAllowed, true)
        try paired.left.setHomeNetworkAllowed(false)
        XCTAssertEqual(try disks.left.open().load(binding: paired.relay.client(.left).binding).homeNetworkAllowed, false)
    }

    private func prepareSharedWebPause(_ disks: (left: PeerRecoveryDisk, right: PeerRecoveryDisk)) async throws
        -> (Paired, SharedWebPause) {
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true,
                                    allowHomeNetworkAfterComparison: true)
        do {
            try await connectDirect(paired)
            let service = SharedWebPause()
            try paired.left.configureWebFallback(PauseWebApproval(binding: paired.relay.client(.left).binding,
                installationID: disks.left.installation, shared: service, side: .left))
            try paired.right.configureWebFallback(PauseWebApproval(binding: paired.relay.client(.right).binding,
                installationID: disks.right.installation, shared: service, side: .right))
            try await paired.left.approveWebFallback()
            try await paired.left.send(.listProjects(requestId: "shared-pause-ticket-arrived"))
            try await paired.right.approveWebFallback()
            try await waitForWebPauseCondition {
                paired.left.webFallbackDisplayState == .active && paired.right.webFallbackDisplayState == .active
            }
            return (paired, service)
        } catch {
            paired.left.suspendWorkspaceLink()
            paired.right.suspendWorkspaceLink()
            throw error
        }
    }

    func testDirectUpWithWebStandbyMakesZeroRelayCallsInQuietMinute() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true,
                                    usingWebIdentity: true, allowHomeNetworkAfterComparison: true)
        let left = paired.left
        let right = paired.right
        // Use real wall-clock Date for both sides so 10 s gates run against real time.
        let leftReal = try makePeer(paired.relay.client(.left), paired.inboxA, recovery: disks.left.open(),
                                    directEnabled: true, now: Date.init, allowHomeNetworkAfterComparison: true)
        let rightReal = try makePeer(paired.relay.client(.right), paired.inboxB, recovery: disks.right.open(),
                                     directEnabled: true, now: Date.init, allowHomeNetworkAfterComparison: true)
        left.suspendWorkspaceLink()
        right.suspendWorkspaceLink()
        defer {
            leftReal.suspendWorkspaceLink()
            rightReal.suspendWorkspaceLink()
        }
        try await leftReal.restore()
        try await rightReal.restore()
        let realPaired: Paired = (paired.relay, leftReal, rightReal, paired.inboxA, paired.inboxB)
        try await exchangeSessions(realPaired)
        try await connectDirect(realPaired)

        let service = CountingIdleWebService()
        let leftWeb = CountingIdleWebClient(binding: paired.relay.client(.left).binding,
                                            installationID: disks.left.installation, service: service, side: .left)
        let rightWeb = CountingIdleWebClient(binding: paired.relay.client(.right).binding,
                                             installationID: disks.right.installation, service: service, side: .right)
        try leftReal.configureWebFallback(leftWeb)
        try rightReal.configureWebFallback(rightWeb)
        try await leftReal.approveWebFallback()
        try await leftReal.send(.listProjects(requestId: "idle-direct-ticket"))
        try await rightReal.approveWebFallback()
        try await waitForWebPauseCondition {
            leftReal.webFallbackDisplayState == .active && rightReal.webFallbackDisplayState == .active
        }
        leftReal.setApplicationHandlers(host: { body, _ in paired.inboxA.receive(body) },
                                        controller: { paired.inboxA.replies.append($0) })
        rightReal.setApplicationHandlers(host: { body, _ in paired.inboxB.receive(body) },
                                         controller: { paired.inboxB.replies.append($0) })
        try await Task.sleep(for: .seconds(1))
        await service.resetCounts()

        let start = ContinuousClock.now
        for second in 1...60 {
            leftReal.pollApplicationPresence()
            rightReal.pollApplicationPresence()
            try await Task.sleep(until: start.advanced(by: .seconds(second)), clock: .continuous)
            XCTAssertTrue(leftReal.isDirectConnected && rightReal.isDirectConnected)
        }

        let leftCounts = await service.counts(.left)
        let rightCounts = await service.counts(.right)
        print("IDLE_RELAY_DIRECT left=\(leftCounts.summary) right=\(rightCounts.summary)")
        XCTAssertEqual(leftCounts.total, 0, "Direct-up quiet minute must make 0 Web relay calls on left: \(leftCounts.summary)")
        XCTAssertEqual(rightCounts.total, 0, "Direct-up quiet minute must make 0 Web relay calls on right: \(rightCounts.summary)")

        // On Direct loss, Web must revalidate status before traffic and deliver a message immediately.
        leftReal.disconnectDirect()
        rightReal.disconnectDirect()
        try await waitForWebPauseCondition {
            leftReal.canCarryApplication && rightReal.canCarryApplication
        }
        let afterLossLeft = await service.counts(.left)
        let afterLossRight = await service.counts(.right)
        XCTAssertGreaterThanOrEqual(afterLossLeft.pauseStatus + afterLossLeft.status, 1, "Left must revalidate Web status on Direct loss")
        XCTAssertGreaterThanOrEqual(afterLossRight.pauseStatus + afterLossRight.status, 1, "Right must revalidate Web status on Direct loss")

        let beforeRequests = paired.inboxB.requests.count
        let sendStart = ContinuousClock.now
        try await leftReal.send(.listProjects(requestId: "idle-direct-loss-immediate"))
        try await waitForWebPauseCondition { paired.inboxB.requests.count > beforeRequests }
        XCTAssertLessThan(sendStart.duration(to: ContinuousClock.now), .seconds(2), "Message after Direct loss must arrive immediately")

        // Pause / Off must also fire immediately.
        let pauseStart = ContinuousClock.now
        try leftReal.setFusionWebAllowed(false)
        try await waitForWebPauseCondition { await service.counts(.left).setPause >= 1 }
        XCTAssertLessThan(pauseStart.duration(to: ContinuousClock.now), .seconds(2), "Turning Fusion Web off must pause immediately")
    }

    func testWebOnlyQuietMinuteUsesAtMostTenRelayCallsPerMac() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true,
                                    usingWebIdentity: true, allowHomeNetworkAfterComparison: true)
        let leftReal = try makePeer(paired.relay.client(.left), paired.inboxA, recovery: disks.left.open(),
                                    directEnabled: true, now: Date.init, allowHomeNetworkAfterComparison: true)
        let rightReal = try makePeer(paired.relay.client(.right), paired.inboxB, recovery: disks.right.open(),
                                     directEnabled: true, now: Date.init, allowHomeNetworkAfterComparison: true)
        paired.left.suspendWorkspaceLink()
        paired.right.suspendWorkspaceLink()
        defer {
            leftReal.suspendWorkspaceLink()
            rightReal.suspendWorkspaceLink()
        }
        try await leftReal.restore()
        try await rightReal.restore()
        let realPaired: Paired = (paired.relay, leftReal, rightReal, paired.inboxA, paired.inboxB)
        try await exchangeSessions(realPaired)
        try await connectDirect(realPaired)

        let service = CountingIdleWebService()
        let leftWeb = CountingIdleWebClient(binding: paired.relay.client(.left).binding,
                                            installationID: disks.left.installation, service: service, side: .left)
        let rightWeb = CountingIdleWebClient(binding: paired.relay.client(.right).binding,
                                             installationID: disks.right.installation, service: service, side: .right)
        try leftReal.configureWebFallback(leftWeb)
        try rightReal.configureWebFallback(rightWeb)
        try await leftReal.approveWebFallback()
        try await leftReal.send(.listProjects(requestId: "idle-web-ticket"))
        try await rightReal.approveWebFallback()
        try await waitForWebPauseCondition {
            leftReal.webFallbackDisplayState == .active && rightReal.webFallbackDisplayState == .active
        }
        leftReal.setApplicationHandlers(host: { body, _ in paired.inboxA.receive(body) },
                                        controller: { paired.inboxA.replies.append($0) })
        rightReal.setApplicationHandlers(host: { body, _ in paired.inboxB.receive(body) },
                                         controller: { paired.inboxB.replies.append($0) })

        let unavailableDirect = NativeMacPeerDirectTransport.loopbackFirstPair(
            offers: { [] }, publish: { _ in }, directAvailable: { false }
        )
        let leftConsent = NativeMacPeerDirectConsent(owner: leftReal, localName: "Left", peerName: "Right",
                                                     approvedByPairing: true, transport: unavailableDirect)
        let rightConsent = NativeMacPeerDirectConsent(owner: rightReal, localName: "Right", peerName: "Left",
                                                      approvedByPairing: true, transport: unavailableDirect)
        defer {
            leftConsent.turnOff()
            rightConsent.turnOff()
        }
        leftConsent.setEnabled(true)
        rightConsent.setEnabled(true)

        // Move to Web-only.
        leftReal.disconnectDirect()
        rightReal.disconnectDirect()
        try await waitForWebPauseCondition {
            leftReal.canCarryApplication && rightReal.canCarryApplication &&
                !leftReal.isDirectConnected && !rightReal.isDirectConnected
        }
        let initialRequests = paired.inboxB.requests.count
        try await leftReal.send(.listProjects(requestId: "idle-web-warm"))
        try await waitForWebPauseCondition { paired.inboxB.requests.count > initialRequests }
        // Let any initial automatic Direct attempt settle before measuring the quiet minute.
        leftConsent.connectAutomaticallyIfReady()
        rightConsent.connectAutomaticallyIfReady()
        try await Task.sleep(for: .seconds(2))
        await service.resetCounts()

        let start = ContinuousClock.now
        for tick in 1...240 {
            leftConsent.connectAutomaticallyIfReady()
            rightConsent.connectAutomaticallyIfReady()
            leftReal.pollApplicationPresence()
            rightReal.pollApplicationPresence()
            try await Task.sleep(until: start.advanced(by: .milliseconds(tick * 250)), clock: .continuous)
            XCTAssertTrue(leftReal.canCarryApplication && rightReal.canCarryApplication, "Web-only carriers must stay online")
        }

        let leftCounts = await service.counts(.left)
        let rightCounts = await service.counts(.right)
        print("IDLE_RELAY_WEB_ONLY left=\(leftCounts.summary) right=\(rightCounts.summary)")
        XCTAssertLessThanOrEqual(leftCounts.total, 10, "Web-only quiet minute must use <= 10 relay calls on left: \(leftCounts.summary)")
        XCTAssertLessThanOrEqual(rightCounts.total, 10, "Web-only quiet minute must use <= 10 relay calls on right: \(rightCounts.summary)")

        // Controls and messages stay immediate after the quiet minute.
        let beforeImmediate = paired.inboxB.requests.count
        let msgStart = ContinuousClock.now
        try await leftReal.send(.listProjects(requestId: "idle-web-immediate"))
        try await waitForWebPauseCondition { paired.inboxB.requests.count > beforeImmediate }
        XCTAssertLessThan(msgStart.duration(to: ContinuousClock.now), .seconds(2), "Message on Web-only must arrive immediately")

        let pauseStart = ContinuousClock.now
        try leftReal.setFusionWebAllowed(false)
        try await waitForWebPauseCondition { await service.counts(.left).setPause >= 1 }
        XCTAssertLessThan(pauseStart.duration(to: ContinuousClock.now), .seconds(2), "Pause on Web-only must fire immediately")
    }

    func testWebOnlyUnansweredPingRetriesOnceAfterTwentySeconds() async throws {
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true,
                                    usingWebIdentity: true, allowHomeNetworkAfterComparison: true)
        let left = try makePeer(paired.relay.client(.left), paired.inboxA, recovery: disks.left.open(),
                                directEnabled: true, now: { clock }, allowHomeNetworkAfterComparison: true)
        let right = try makePeer(paired.relay.client(.right), paired.inboxB, recovery: disks.right.open(),
                                 directEnabled: true, now: { clock }, allowHomeNetworkAfterComparison: true)
        paired.left.suspendWorkspaceLink()
        paired.right.suspendWorkspaceLink()
        defer {
            left.suspendWorkspaceLink()
            right.suspendWorkspaceLink()
        }
        try await left.restore()
        try await right.restore()
        let realPaired: Paired = (paired.relay, left, right, paired.inboxA, paired.inboxB)
        try await exchangeSessions(realPaired)
        try await connectDirect(realPaired)

        let service = CountingIdleWebService()
        let leftWeb = CountingIdleWebClient(binding: paired.relay.client(.left).binding,
                                            installationID: disks.left.installation, service: service, side: .left)
        let rightWeb = CountingIdleWebClient(binding: paired.relay.client(.right).binding,
                                             installationID: disks.right.installation, service: service, side: .right)
        try left.configureWebFallback(leftWeb)
        try right.configureWebFallback(rightWeb)
        try await left.approveWebFallback()
        try await left.send(.listProjects(requestId: "retry-ping-ticket"))
        try await right.approveWebFallback()
        try await waitForWebPauseCondition {
            left.webFallbackDisplayState == .active && right.webFallbackDisplayState == .active
        }
        left.setApplicationHandlers(host: { body, _ in paired.inboxA.receive(body) },
                                    controller: { paired.inboxA.replies.append($0) })
        right.setApplicationHandlers(host: { body, _ in paired.inboxB.receive(body) },
                                     controller: { paired.inboxB.replies.append($0) })

        // Move to Web-only.
        left.disconnectDirect()
        right.disconnectDirect()
        try await waitForWebPauseCondition {
            left.canCarryApplication && right.canCarryApplication &&
                !left.isDirectConnected && !right.isDirectConnected
        }

        // Simulate the peer missing the first ping (suspend right so no pong is returned).
        right.suspendWorkspaceLink()
        try await Task.sleep(for: .milliseconds(50))
        await service.resetCounts()

        // t = 0: first ping goes out (advance past any earlier presence timestamp).
        clock = clock.addingTimeInterval(65)
        left.pollApplicationPresence()
        try await waitForWebPauseCondition { await service.counts(.left).send == 1 }

        // t + 19 s: too early for retry.
        clock = clock.addingTimeInterval(19)
        left.pollApplicationPresence()
        try await Task.sleep(for: .milliseconds(100))
        let at19 = await service.counts(.left).send
        XCTAssertEqual(at19, 1, "Must not retry unanswered Web ping before 20 s")

        // t + 20 s: one retry ping must be sent.
        clock = clock.addingTimeInterval(1)
        left.pollApplicationPresence()
        try await waitForWebPauseCondition { await service.counts(.left).send == 2 }
        let at20 = await service.counts(.left).send
        XCTAssertEqual(at20, 2, "Unanswered Web ping must retry once after 20 s")

        // t + 40 s (20 s after retry): must NOT send a second retry.
        clock = clock.addingTimeInterval(20)
        left.pollApplicationPresence()
        try await Task.sleep(for: .milliseconds(100))
        let at40 = await service.counts(.left).send
        XCTAssertEqual(at40, 2, "Must send at most one retry before the next 60 s interval")
    }

    private func waitForWebPauseCondition(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the Web pause fixture")
                throw NativeMacPeerLink.Failure.unavailable
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testActiveWebPauseKeepsDirectAndReconcilesLostAnswerBeforeResume() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true,
                                    allowHomeNetworkAfterComparison: true)
        defer {
            paired.left.suspendWorkspaceLink()
            paired.right.suspendWorkspaceLink()
        }
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = PauseWebApproval(binding: paired.relay.client(.right).binding,
                                     installationID: disks.right.installation)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        try await paired.left.send(.listProjects(requestId: "pause-ticket-arrived"))
        try await paired.right.approveWebFallback()
        XCTAssertEqual(try disks.right.open().load(binding: right.binding).webEnrollment, .active)

        await right.loseNextPauseAnswer()
        try paired.right.setFusionWebAllowed(false)
        XCTAssertEqual(paired.right.webFallbackDisplayState, .offUnconfirmed)
        XCTAssertTrue(paired.right.isDirectConnected)
        try await paired.right.retryFusionWebPause()
        let off = try disks.right.open().load(binding: right.binding)
        XCTAssertEqual(off.fusionWebAllowed, false)
        XCTAssertEqual(off.webPauseConfirmedPaused, true)
        XCTAssertNil(off.webPauseIntent)
        XCTAssertEqual(paired.right.webFallbackDisplayState, .off)
        XCTAssertTrue(paired.right.isDirectConnected)

        try paired.right.setFusionWebAllowed(true)
        try await paired.right.retryFusionWebPause()
        let on = try disks.right.open().load(binding: right.binding)
        XCTAssertEqual(on.fusionWebAllowed, true)
        XCTAssertEqual(on.webPauseConfirmedPaused, false)
        XCTAssertNil(on.webPauseIntent)
        XCTAssertTrue(paired.right.isDirectConnected)
        let writes = await right.pauseWrites
        let lostAnswers = await right.lostPauseAnswers
        XCTAssertGreaterThanOrEqual(writes, 2)
        XCTAssertEqual(lostAnswers, 1)

        paired.right.disconnectDirect()
        await right.pauseOnNextSend()
        do {
            try await paired.right.send(.listProjects(requestId: "peer-paused-not-enqueued"))
            XCTFail("A paused Web route admitted a frame")
        } catch NativeMacPeerWebPauseError.paused {}
        XCTAssertEqual(paired.right.webFallbackDisplayState, .pausedByOtherMac)
        XCTAssertTrue(paired.right.hasStagedMessage)
        XCTAssertFalse(paired.right.hasInterruptedDelivery,
                       "The paused refusal cannot become an uncertain delivery receipt")
        let webSends = await right.frameSends
        XCTAssertEqual(webSends, 1)
    }

    func testMigratedSavedOnObservesServerPauseWithoutImplicitResume() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true,
                                    allowHomeNetworkAfterComparison: true)
        defer { paired.left.suspendWorkspaceLink() }
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = PauseWebApproval(binding: paired.relay.client(.right).binding,
                                     installationID: disks.right.installation)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        try await paired.left.send(.listProjects(requestId: "migration-ticket-arrived"))
        try await paired.right.approveWebFallback()
        await right.pauseLocallyForFixture()
        paired.right.suspendWorkspaceLink()

        let before = disks.right.open()
        _ = try before.load(binding: right.binding)
        try before.change { $0.webPauseConfirmedPaused = nil }
        let reopened = try makePeer(paired.relay.client(.right, classicAvailable: false), Inbox(),
                                    recovery: disks.right.open(),
                                    directEnabled: true)
        defer { reopened.suspendWorkspaceLink() }
        try reopened.configureWebFallback(right)
        do { try await reopened.restore() }
        catch { XCTFail("A saved paused pair must offer Resume while Classic is unreachable: \(error)"); return }
        let saved = try disks.right.open().load(binding: right.binding)
        XCTAssertEqual(saved.fusionWebAllowed, true)
        XCTAssertEqual(saved.webPauseConfirmedPaused, true)
        XCTAssertNil(saved.webPauseIntent)
        XCTAssertEqual(reopened.webFallbackDisplayState, .pausedOnThisMac)
        XCTAssertNil(reopened.linkedID, "A paused offline pair cannot become a verified session")
        XCTAssertTrue(reopened.canManageSavedWebPause, "Settings can offer Resume before a new peer hello")
        let writes = await right.pauseWrites
        XCTAssertEqual(writes, 0, "Migration cannot synthesize an On CAS")
        XCTAssertFalse(reopened.canCarryApplication, "Pause controls do not authenticate a peer session")

        let framesBeforeResume = await right.frameSends
        try reopened.setFusionWebAllowed(true)
        try await reopened.retryFusionWebPause()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await right.frameSends == framesBeforeResume && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let framesAfterResume = await right.frameSends
        XCTAssertEqual(framesAfterResume, framesBeforeResume + 1,
                       "Resume sends a fresh hello while application traffic remains fenced")
        XCTAssertFalse(reopened.canCarryApplication)
        let resumed = try disks.right.open().load(binding: right.binding)
        XCTAssertEqual(resumed.paired.linkId, saved.paired.linkId)
        XCTAssertEqual(resumed.paired.peerPublicKey, saved.paired.peerPublicKey)
        XCTAssertEqual(resumed.webPauseConfirmedPaused, false)
        XCTAssertNil(resumed.webPauseIntent)

        reopened.suspendWorkspaceLink()
        await right.resumeLocallyForFixture()
        let secondStore = disks.right.open()
        _ = try secondStore.load(binding: right.binding)
        try secondStore.change { $0.webPauseConfirmedPaused = nil }
        let unpaused = try makePeer(paired.relay.client(.right, classicAvailable: false), Inbox(),
                                    recovery: disks.right.open(),
                                    directEnabled: true)
        defer { unpaused.suspendWorkspaceLink() }
        try unpaused.configureWebFallback(right)
        try await unpaused.restore()
        let after = try disks.right.open().load(binding: right.binding)
        XCTAssertEqual(after.webPauseConfirmedPaused, false)
        XCTAssertNil(after.webPauseIntent)
        XCTAssertFalse(unpaused.canCarryApplication, "Web hello still needs fresh peer epoch proof")
        let laterWrites = await right.pauseWrites
        XCTAssertEqual(laterWrites, 1, "Only the explicit Resume may write")
    }

    func testReenablingWebDoesNotRehabilitateAPendingVoteAfterDirectWasClosed() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true,
                                    allowHomeNetworkAfterComparison: true)
        try await connectDirect(paired)
        let left = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                       installationID: disks.left.installation)
        let right = DeferredWebApproval(binding: paired.relay.client(.right).binding,
                                        installationID: disks.right.installation, hold: .approve)
        try paired.left.configureWebFallback(left)
        try paired.right.configureWebFallback(right)
        try await paired.left.approveWebFallback()
        try await paired.left.send(.listProjects(requestId: "ticket-arrived"))
        let vote = Task { try await paired.right.approveWebFallback() }
        try await right.waitForHeldResponse()
        await right.release(as: .pending(expiresAt: PeerFixture.now.addingTimeInterval(3_600)))
        try await vote.value
        try paired.right.setHomeNetworkAllowed(false)
        try paired.right.setFusionWebAllowed(false)
        await right.recordServerActivation()
        let before = await right.statusRequests
        try paired.right.setFusionWebAllowed(true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(paired.right.isDirectConnected)
        XCTAssertNotEqual(paired.right.webFallbackDisplayState, .active)
        let after = await right.statusRequests
        XCTAssertEqual(after, before)
        let saved = try disks.right.open().load(binding: right.binding)
        XCTAssertEqual(saved.webVoteInvalidated, true)
        paired.left.suspendWorkspaceLink()
        paired.right.suspendWorkspaceLink()
    }

    func testRetiringAnUncertainStopOrDecisionLeavesTheAdmittedRunAvailableForRealHostEvents() async throws {
        for isStop in [false, true] {
            let disks = try makeRecoveryDisks()
            var paired = try await pair(recovery: disks, directEnabled: true)
            let binding = paired.relay.client(.left).binding
            let owner = LocalProfileID()
            let id = UUID().uuidString.lowercased(), approvalID = UUID().uuidString.lowercased()
            var run = NativeMacLinkedChatClient.Run(id: id, threadID: "sample-thread", projectID: "sample-project",
                linkedChatID: "sample-chat", prompt: "Keep this already started turn", modelID: nil)
            run.started = true
            run.stopping = isStop
            if !isStop { run.approval = .init(id: approvalID, summary: "Sample review", deadline: 99_000, submitted: true) }
            try paired.left.saveControllerCheckpoint(.init(activeRun: run), owner: owner)
            paired.left.suspendWorkspaceLink()

            let pending = disks.left.open()
            _ = try pending.load(binding: binding)
            let message: NativeDeviceLinkBody = isStop ? .stop(runId: id) :
                .decision(runId: id, approvalId: approvalID, allow: true)
            let encoded = try message.json()
            try pending.change { $0.pending = .init(body: encoded, mayHaveBeenSent: true, requiresPeerReceipt: true) }

            paired.left = try makePeer(paired.relay.client(.left), Inbox(), recovery: disks.left.open(), directEnabled: true)
            try await paired.left.restore()
            try await exchangeSessions(paired)
            try paired.left.discardInterruptedDelivery()
            let checkpoint = try paired.left.controllerInbox(owner: owner).checkpoint
            XCTAssertEqual(checkpoint.activeRun?.id, id)
            XCTAssertTrue(checkpoint.activeRun?.isActive == true, "The old request was uncertain, not the admitted run")
            XCTAssertEqual(checkpoint.activeRun?.stopping, isStop)
            if !isStop { XCTAssertEqual(checkpoint.activeRun?.approval?.submitted, true) }
            XCTAssertFalse(paired.left.hasStagedMessage)
            paired.left.suspendWorkspaceLink()
            paired.right.suspendWorkspaceLink()
        }
    }

    func testStoppedRestoreCannotApplyLateWebStatusToTheSavedPair() async throws {
        let disks = try makeRecoveryDisks()
        let pair = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true)
        let binding = pair.relay.client(.right).binding
        pair.left.suspendWorkspaceLink()
        pair.right.suspendWorkspaceLink()
        let pending = disks.right.open()
        _ = try pending.load(binding: binding)
        try pending.change {
            $0.webEnrollment = .pending
            $0.webVoteInvalidated = false
        }

        let classic = pair.relay.client(.right, classicAvailable: false)
        let web = DeferredWebApproval(binding: binding, installationID: disks.right.installation, hold: .status)
        let reopened = try makePeer(classic, Inbox(), recovery: disks.right.open(), directEnabled: true)
        try reopened.configureWebFallback(web)
        let restore = Task { try await reopened.restore() }
        try await web.waitForHeldResponse()
        reopened.suspendWorkspaceLink()
        await web.release(as: .active)
        do {
            try await restore.value
            XCTFail("The old restore must not complete")
        } catch NativeMacPeerLink.Failure.notPaired {}
        XCTAssertEqual(try disks.right.open().load(binding: binding).webEnrollment, .pending)
        XCTAssertFalse(reopened.canCarryApplication)
    }

    func testDecisionIsDefinitelyUnsentWhenThePendingRecordSaveFails() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true)
        try await connectDirect(paired)
        let owner = LocalProfileID()
        let runID = UUID().uuidString.lowercased(), approvalID = UUID().uuidString.lowercased()
        var run = NativeMacLinkedChatClient.Run(id: runID, threadID: "sample-thread", projectID: "sample-project",
            linkedChatID: "sample-chat", prompt: "Review sample change", modelID: nil)
        run.started = true
        run.approval = .init(id: approvalID, summary: "Review", deadline: 99_000)
        try paired.left.saveControllerCheckpoint(.init(activeRun: run), owner: owner)
        disks.left.witness.failNextSave()
        do {
            try await paired.left.send(.decision(runId: runID, approvalId: approvalID, allow: true),
                                       requiringPeerReceipt: true)
            XCTFail("Pending-record storage must refuse the decision")
        } catch NativeMacLinkedChatClient.WriteFailure.notSubmitted {
        } catch {
            XCTFail("A storage error before the transport write must leave this approval editable: \(error)")
        }
        XCTAssertTrue(paired.inboxB.requests.isEmpty)
        let reopened = disks.left.open()
        let saved = try reopened.load(binding: paired.relay.client(.left).binding)
        XCTAssertNil(saved.pending)
        XCTAssertEqual(try reopened.controllerInbox(owner: owner).checkpoint.activeRun?.approval?.submitted, false)
    }

    func testCancelledWebPreparationDoesNotPersistLateActivation() async throws {
        let disks = try makeRecoveryDisks()
        let paired = try await pair(recovery: disks, directEnabled: true, usingWebIdentity: true)
        try await connectDirect(paired)
        let transport = DeferredWebApproval(binding: paired.relay.client(.left).binding,
                                            installationID: disks.left.installation, hold: .prepare)
        try paired.left.configureWebFallback(transport)
        let approval = Task { try await paired.left.approveWebFallback() }
        try await transport.waitForHeldResponse()
        approval.cancel()
        await transport.release(as: .active)
        do {
            try await approval.value
            XCTFail("Cancelled Web preparation succeeded")
        } catch is CancellationError {}
        let saved = try disks.left.open().load(binding: paired.relay.client(.left).binding)
        XCTAssertEqual(saved.webEnrollment, .pending)
        XCTAssertNotEqual(paired.left.webFallbackDisplayState, .active)
        paired.left.suspendWorkspaceLink()
        paired.right.suspendWorkspaceLink()
    }

    private func connectDirect(_ paired: Paired) async throws {
        let (leftSocket, rightSocket) = try await directSockets()
        async let leftApproval: Void = paired.left.approveDirect(leftSocket)
        async let rightApproval: Void = paired.right.approveDirect(rightSocket)
        _ = try await (leftApproval, rightApproval)
    }

    private func directSockets() async throws -> (NativeMacPeerLoopbackSocket, NativeMacPeerLoopbackSocket) {
        let listener = try await NativeMacPeerLoopbackListener.start()
        defer { listener.close() }
        let client = try await NativeMacPeerLoopbackSocket.connect(port: listener.port)
        let server = try await listener.accept()
        return (client, server)
    }

    private func directApprovalSucceeded(_ link: NativeMacPeerLink, _ socket: NativeMacPeerLoopbackSocket,
                                         consentContext: Data = Data()) async -> Bool {
        do { try await link.approveDirect(socket, consentContext: consentContext); return true }
        catch { return false }
    }
    #endif

    private func assertNotReady(_ link: NativeMacPeerLink, _ body: NativeDeviceLinkBody) async {
        do {
            try await link.send(body)
            XCTFail("Application send must wait for the peer")
        } catch let error as NativeMacPeerLink.Failure {
            XCTAssertEqual(error, .notPaired)
        } catch { XCTFail("Unexpected failure: \(error)") }
    }

    private func expectRestoreFailure(_ expected: NativeMacPeerRecoveryFailure, _ action: () async throws -> Void) async {
        do { try await action(); XCTFail("Expected \(expected)") }
        catch let error as NativeMacPeerRecoveryFailure { XCTAssertEqual(error, expected) }
        catch { XCTFail("Unexpected failure: \(error)") }
    }

    private func exchangeSessions(_ paired: Paired) async throws {
        // Each side has one hello, one reply, and at most one reciprocal ready.
        for _ in 0..<3 {
            try await paired.left.listen()
            try await paired.right.listen()
        }
        XCTAssertEqual(paired.left.linkedID, PeerExchange.linkID)
        XCTAssertEqual(paired.right.linkedID, PeerExchange.linkID)
    }

    private func makeRecoveryDisks(protectWitnesses: Bool = false) throws -> (left: PeerRecoveryDisk, right: PeerRecoveryDisk) {
        let base = protectWitnesses ? URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            : FileManager.default.temporaryDirectory
        let root = base.appendingPathComponent("fusion-mac-peer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return (try PeerRecoveryDisk(root: root, name: "left", protectWitness: protectWitnesses),
                try PeerRecoveryDisk(root: root, name: "right", protectWitness: protectWitnesses))
    }

    private typealias Paired = (relay: PeerFixture, left: NativeMacPeerLink, right: NativeMacPeerLink,
                                inboxA: Inbox, inboxB: Inbox)

    private func pair(recovery: (left: PeerRecoveryDisk, right: PeerRecoveryDisk)? = nil,
                      directEnabled: Bool = false, rightNow: @escaping () -> Date = { PeerFixture.now },
                      usingWebIdentity: Bool = false, allowHomeNetworkAfterComparison: Bool = false) async throws -> Paired {
        let relay = try PeerFixture(issuer: usingWebIdentity ? "https://scoped-mac-fixture.example.test"
                                                              : "https://mac-peer-fixture.example.test")
        let inboxA = Inbox(), inboxB = Inbox()
        let left = try makePeer(relay.client(.left), inboxA, recovery: recovery?.left.open(), directEnabled: directEnabled,
                                allowHomeNetworkAfterComparison: allowHomeNetworkAfterComparison)
        let right = try makePeer(relay.client(.right), inboxB, recovery: recovery?.right.open(),
                                 directEnabled: directEnabled, now: rightNow,
                                 allowHomeNetworkAfterComparison: allowHomeNetworkAfterComparison)
        let offer = try await left.beginOffer()
        try await right.claim(linkID: offer.linkID, code: offer.code)
        try await left.listen()
        try await right.listen()
        try await left.listen()
        XCTAssertEqual(left.comparisonWords.count, 4)
        XCTAssertEqual(left.comparisonWords, right.comparisonWords)
        XCTAssertNil(left.linkedID)
        XCTAssertNil(right.linkedID)
        try await left.approveComparison()
        XCTAssertNil(left.linkedID)
        try await right.approveComparison()
        try await left.listen()
        XCTAssertNil(left.linkedID, "A single local confirmation is still pending on the relay")
        try await right.listen()
        try await left.listen()
        try await right.listen()
        let pair: Paired = (relay, left, right, inboxA, inboxB)
        if recovery != nil { try await exchangeSessions(pair) }
        XCTAssertEqual(left.linkedID, offer.linkID)
        XCTAssertEqual(right.linkedID, offer.linkID)
        return pair
    }

    private func makePeer(_ client: PeerRelay, _ inbox: Inbox,
                          recovery: NativeMacPeerRecoveryStore? = nil, directEnabled: Bool = false,
                          now: @escaping () -> Date = { PeerFixture.now },
                          allowHomeNetworkAfterComparison: Bool = false) throws -> NativeMacPeerLink {
        try XCTUnwrap(NativeMacPeerLink(enabled: true, relay: client, now: now,
                                      recovery: recovery, directEnabled: directEnabled,
                                      allowHomeNetworkAfterComparison: allowHomeNetworkAfterComparison,
                                      host: { inbox.receive($0) }, controller: { inbox.replies.append($0) }))
    }

    @MainActor private final class Inbox {
        var requests: [NativeDeviceLinkEnvelope.Opened] = []
        var replies: [NativeDeviceLinkBody] = []
        var afterRequest: (() -> Void)?

        func receive(_ request: NativeDeviceLinkEnvelope.Opened) {
            requests.append(request)
            afterRequest?()
        }
    }
}

private enum PeerSide: Hashable, Sendable {
    case left, right
    var other: Self { self == .left ? .right : .left }
}

#if DEBUG && !FUSION_RELEASE_BUILD
private actor DeferredWebApproval: NativeMacPeerWebFallbackRelaying {
    enum Hold { case prepare, approve, status }

    nonisolated let binding: NativeDeviceLinkBinding
    nonisolated let installationID: UUID
    nonisolated let isAdvertised = true
    private let hold: Hold?
    private var reply: CheckedContinuation<NativeMacPeerWebFallbackState, Error>?
    private var serverState: NativeMacPeerWebFallbackState?
    private(set) var sentLinks: [String] = []
    private(set) var statusRequests = 0

    init(binding: NativeDeviceLinkBinding, installationID: UUID, hold: Hold? = nil) {
        self.binding = binding
        self.installationID = installationID
        self.hold = hold
    }

    func prepare(linkID: String, role: NativeMacPeerWebFallbackRole, ticket: String) async throws
        -> NativeMacPeerWebFallbackState {
        if hold == .prepare { return try await withCheckedThrowingContinuation { reply = $0 } }
        return .pending(expiresAt: PeerFixture.now.addingTimeInterval(3_600))
    }

    func approve(linkID: String, hostTicket: String, guestTicket: String) async throws
        -> NativeMacPeerWebFallbackState {
        if hold == .approve { return try await withCheckedThrowingContinuation { reply = $0 } }
        return .pending(expiresAt: PeerFixture.now.addingTimeInterval(3_600))
    }

    func status(linkID: String) async throws -> NativeMacPeerWebFallbackState {
        statusRequests += 1
        if hold == .status { return try await withCheckedThrowingContinuation { reply = $0 } }
        return serverState ?? .pending(expiresAt: PeerFixture.now.addingTimeInterval(3_600))
    }

    func send(linkID: String, frame: String) async throws -> String {
        guard serverState != nil else { throw NativeMacPeerLink.Failure.unavailable }
        sentLinks.append(linkID)
        return UUID().uuidString.lowercased()
    }
    func receive(linkID: String, waitMilliseconds: Int) async throws -> [NativeMacPeerWebFallbackEvent] {
        throw NativeMacPeerLink.Failure.unavailable
    }
    func acknowledge(linkID: String, id: String) async throws {}
    func revoke(linkID: String) async throws {}

    func waitForHeldResponse() async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while reply == nil {
            guard ContinuousClock.now < deadline else { throw NativeMacPeerLink.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func recordServerActivation() { serverState = .active }

    func loseVoteAnswerAfterServerActivates() {
        serverState = .active
        let continuation = reply
        reply = nil
        continuation?.resume(throwing: NativeDeviceLinkRelayError.transportUnavailable)
    }

    func release(as state: NativeMacPeerWebFallbackState) {
        let continuation = reply
        reply = nil
        continuation?.resume(returning: state)
    }
}

private actor SharedWebPause {
    private var sides: [PeerSide: NativeMacPeerWebPauseView.Side] = [:]
    private var receiving: Set<PeerSide> = []
    private var refused: Set<PeerSide> = []
    private var holdRight = false
    private var rightReceive: CheckedContinuation<Void, Never>?
    private var rightPause: CheckedContinuation<Void, Never>?

    var isCheckingRightPause: Bool { rightPause != nil }

    func holdRightReplies() { holdRight = true }

    func releaseRightReceive() {
        let response = rightReceive
        rightReceive = nil
        response?.resume()
    }

    func releaseOutstandingReplies() {
        holdRight = false
        releaseRightReceive()
        let response = rightPause
        rightPause = nil
        response?.resume()
    }

    func pauseStatus(_ side: PeerSide) async -> NativeMacPeerWebPauseView {
        if side == .right, holdRight, paused(side), rightPause == nil {
            await withCheckedContinuation { rightPause = $0 }
        }
        return view(side)
    }

    func isReceiving(_ side: PeerSide) -> Bool { receiving.contains(side) }
    func refusedSend(_ side: PeerSide) -> Bool { refused.contains(side) }

    func view(_ side: PeerSide) -> NativeMacPeerWebPauseView {
        let initial = NativeMacPeerWebPauseView.Side(paused: false, revision: 0)
        return .init(local: sides[side] ?? initial, peer: sides[side.other] ?? initial)
    }

    func setPause(_ paused: Bool, side: PeerSide, expectedRevision: UInt64) -> NativeMacPeerWebPauseWriteResult {
        let current = view(side)
        guard current.local.revision == expectedRevision else { return .conflict(current) }
        sides[side] = .init(paused: paused, revision: expectedRevision + 1)
        return .applied(view(side))
    }

    func send(_ side: PeerSide) throws -> String {
        if paused(side) {
            refused.insert(side)
            throw NativeMacPeerWebPauseError.paused
        }
        return UUID().uuidString.lowercased()
    }

    func receive(_ side: PeerSide) async throws -> [NativeMacPeerWebFallbackEvent] {
        guard !paused(side) else { throw NativeMacPeerWebPauseError.paused }
        receiving.insert(side)
        defer { receiving.remove(side) }
        if side == .right, holdRight, rightReceive == nil {
            // The response was sampled before the peer paused.
            await withCheckedContinuation { rightReceive = $0 }
        } else {
            try await Task.sleep(for: .seconds(4))
        }
        return []
    }

    private func paused(_ side: PeerSide) -> Bool {
        let current = view(side)
        return current.local.paused || current.peer.paused
    }
}

private actor PauseWebApproval: NativeMacPeerWebFallbackRelaying {
    nonisolated let binding: NativeDeviceLinkBinding
    nonisolated let installationID: UUID
    nonisolated let isAdvertised = true
    nonisolated let supportsPause = true
    private let shared: SharedWebPause?
    private let side: PeerSide
    private var paused = false
    private var peerPaused = false
    private var revision: UInt64 = 0
    private var loseAnswer = false
    private var pauseWhenSending = false
    private(set) var pauseWrites = 0
    private(set) var lostPauseAnswers = 0
    private(set) var frameSends = 0

    init(binding: NativeDeviceLinkBinding, installationID: UUID, shared: SharedWebPause? = nil,
         side: PeerSide = .left) {
        self.binding = binding
        self.installationID = installationID
        self.shared = shared
        self.side = side
    }

    private var view: NativeMacPeerWebPauseView {
        .init(local: .init(paused: paused, revision: revision),
              peer: .init(paused: peerPaused, revision: 0))
    }

    func loseNextPauseAnswer() { loseAnswer = true }
    func pauseOnNextSend() { pauseWhenSending = true }
    func pauseLocallyForFixture() {
        paused = true
        revision += 1
    }
    func resumeLocallyForFixture() {
        paused = false
        revision += 1
    }

    func prepare(linkID: String, role: NativeMacPeerWebFallbackRole, ticket: String) async throws
        -> NativeMacPeerWebFallbackState {
        .pending(expiresAt: PeerFixture.now.addingTimeInterval(3_600))
    }

    func approve(linkID: String, hostTicket: String, guestTicket: String) async throws
        -> NativeMacPeerWebFallbackState { .active }

    func status(linkID: String) async throws -> NativeMacPeerWebFallbackState { .active }
    func pauseStatus(linkID: String) async throws -> NativeMacPeerWebPauseStatus {
        if let shared { return .active(await shared.pauseStatus(side)) }
        return .active(view)
    }

    func setPause(linkID: String, paused: Bool, expectedRevision: UInt64) async throws
        -> NativeMacPeerWebPauseWriteResult {
        pauseWrites += 1
        if let shared { return await shared.setPause(paused, side: side, expectedRevision: expectedRevision) }
        guard expectedRevision == revision else { return .conflict(view) }
        self.paused = paused
        revision += 1
        if loseAnswer {
            loseAnswer = false
            lostPauseAnswers += 1
            throw NativeDeviceLinkRelayError.transportUnavailable
        }
        return .applied(view)
    }

    func send(linkID: String, frame: String) async throws -> String {
        frameSends += 1
        if let shared { return try await shared.send(side) }
        if pauseWhenSending {
            pauseWhenSending = false
            peerPaused = true
            throw NativeMacPeerWebPauseError.paused
        }
        if paused || peerPaused { throw NativeMacPeerWebPauseError.paused }
        return UUID().uuidString.lowercased()
    }
    func receive(linkID: String, waitMilliseconds: Int) async throws -> [NativeMacPeerWebFallbackEvent] {
        if let shared { return try await shared.receive(side) }
        throw NativeDeviceLinkRelayError.transportUnavailable
    }
    func acknowledge(linkID: String, id: String) async throws {}
    func revoke(linkID: String) async throws {}
}
#endif

private struct PeerFixture {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    let exchange: PeerExchange
    let issuer: NativeIssuer
    let account: String
    let left = UUID()
    let right = UUID()

    init(issuer: String = "https://mac-peer-fixture.example.test") throws {
        self.issuer = try NativeIssuer(issuer)
        account = NativeDeviceLinkCrypto.accountBinding(issuer: self.issuer.rawValue, ownerID: "synthetic-mac-peers")
        exchange = PeerExchange(account: account)
    }

    func client(_ side: PeerSide, supported: Bool = true, account: String? = nil,
                classicAvailable: Bool = true) -> PeerRelay {
        .init(binding: .init(issuer: issuer, sessionID: side == .left ? left : right, accountBinding: account ?? self.account),
              supportsMacPeers: supported, side: side, exchange: exchange, classicAvailable: classicAvailable)
    }
}

private actor PeerExchange {
    enum Action: Equatable, Sendable { case offer, list, claim, confirm, links }
    static let phoneID = String(repeating: "b", count: 32)
    static let linkID = String(repeating: "a", count: 32)
    private let account: String
    private var offered = false
    private var foreignOffer = false
    private var claimed = false
    private var confirmations: Set<PeerSide> = []
    private var events: [PeerSide: [NativeDeviceLinkEvent]] = [:]
    private var refuseNext = false
    private var interruptNext = false
    private var hasPhone = false
    private(set) var routing: [Action] = []
    private(set) var receipts: [String] = []
    private(set) var attempts: [String] = []

    init(account: String) { self.account = account }

    private var offer: NativeDeviceLinkOffer {
        .init(linkID: Self.linkID, accountBinding: foreignOffer ? "foreign-account" : account,
              expiresAt: PeerFixture.now.addingTimeInterval(300))
    }

    func setForeignOffer() { foreignOffer = true; offered = true }
    func refuseNextSend() { refuseNext = true }
    func interruptNextSendAfterAccepting() { interruptNext = true }
    func retainPhoneLink() { hasPhone = true }

    func links() -> [NativeDeviceLinkRelayLink] {
        routing.append(.links)
        var rows: [NativeDeviceLinkRelayLink] = []
        if claimed, confirmations.count == 2 {
            rows.append(.init(linkID: Self.linkID, createdAt: PeerFixture.now))
        }
        if hasPhone { rows.append(.init(linkID: Self.phoneID, createdAt: PeerFixture.now)) }
        return rows
    }

    func makeOffer(_ side: PeerSide) throws -> NativeDeviceLinkOffer {
        guard side == .left, !offered else { throw NativeDeviceLinkRelayError.invalidResponse }
        routing.append(.offer)
        offered = true
        return offer
    }

    func list(_ side: PeerSide) -> [NativeDeviceLinkOffer] {
        routing.append(.list)
        return side == .right && offered && !claimed ? [offer] : []
    }

    func claim(_ side: PeerSide, id: String) throws -> NativeDeviceLinkOffer {
        routing.append(.claim)
        guard side == .right, offered, !claimed, id == Self.linkID else { throw NativeDeviceLinkRelayError.invalidResponse }
        claimed = true
        events[.left, default: []].append(.claimed(id: UUID().uuidString, linkID: id))
        return offer
    }

    func send(_ side: PeerSide, id: String, frame: String) throws {
        guard claimed, id == Self.linkID else { throw NativeDeviceLinkRelayError.invalidResponse }
        attempts.append(frame)
        if refuseNext {
            refuseNext = false
            throw NativeDeviceLinkRelayError.http(status: 429, code: nil)
        }
        events[side.other, default: []].append(.frame(id: UUID().uuidString, linkID: id, frame: frame))
        if interruptNext {
            interruptNext = false
            throw NativeDeviceLinkRelayError.streamInterrupted
        }
    }

    func confirm(_ side: PeerSide, id: String) throws -> Bool {
        guard claimed, id == Self.linkID else { throw NativeDeviceLinkRelayError.invalidResponse }
        routing.append(.confirm)
        confirmations.insert(side)
        if confirmations.count == 2 {
            for side in [PeerSide.left, .right] {
                events[side, default: []].append(.linked(id: UUID().uuidString, linkID: id))
            }
        }
        return confirmations.count == 2
    }

    func revoke(_ side: PeerSide, id: String) throws {
        guard claimed, id == Self.linkID else { throw NativeDeviceLinkRelayError.invalidResponse }
        claimed = false
        events[side.other, default: []].append(.revoked(id: UUID().uuidString, linkID: id))
    }

    func acknowledge(_ id: String) { receipts.append(id) }
    func take(_ side: PeerSide) -> [NativeDeviceLinkEvent] { events.removeValue(forKey: side) ?? [] }
}

private struct PeerRelay: NativeDeviceLinkRelaying {
    let binding: NativeDeviceLinkBinding
    let supportsMacPeers: Bool
    let side: PeerSide
    let exchange: PeerExchange
    let classicAvailable: Bool

    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        for frame in await exchange.take(side) { try await event(frame) }
    }

    func offer() async throws -> NativeDeviceLinkOffer { throw NativeDeviceLinkRelayError.invalidResponse }
    func offerMacPeer() async throws -> NativeDeviceLinkOffer { try await exchange.makeOffer(side) }
    func macPeerOffers() async throws -> [NativeDeviceLinkOffer] { await exchange.list(side) }
    func claim(linkID: String) async throws -> NativeDeviceLinkOffer { try await exchange.claim(side, id: linkID) }
    func links() async throws -> [NativeDeviceLinkRelayLink] {
        guard classicAvailable else { throw NativeDeviceLinkRelayError.transportUnavailable }
        return await exchange.links()
    }
    func send(linkID: String, frame: String) async throws {
        guard classicAvailable else { throw NativeDeviceLinkRelayError.transportUnavailable }
        try await exchange.send(side, id: linkID, frame: frame)
    }
    func confirm(linkID: String) async throws -> Bool { try await exchange.confirm(side, id: linkID) }
    func acknowledge(id: String) async throws { await exchange.acknowledge(id) }
    func revoke(linkID: String) async throws { try await exchange.revoke(side, id: linkID) }
}

private struct PeerRecoveryDisk {
    let installation = UUID()
    let profile: PeerTestStorage
    let witness: PeerTestStorage
    private let protectedWitness: NativeMacPeerProtectedWitness?

    init(root: URL, name: String, protectWitness: Bool = false) throws {
        let directory = root.appendingPathComponent(name)
        let protected = root.appendingPathComponent(name + "-witness")
        for path in [directory, protected] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        profile = PeerTestStorage(url: directory.appendingPathComponent("mac-peer"))
        witness = PeerTestStorage(url: protected.appendingPathComponent("anchor"))
        if protectWitness {
            let file = try NativeMacPeerProtectedWitness(directory: protected,
                installation: installation, keyStorage: ProtectedWitnessFixtureKey())
            protectedWitness = file
        } else {
            protectedWitness = nil
        }
    }

    @MainActor func open() -> NativeMacPeerRecoveryStore {
        let activeWitness: any NativeDeviceLinkSecretStorage
        if let protectedWitness { activeWitness = protectedWitness }
        else { activeWitness = witness }
        return NativeMacPeerRecoveryStore(installation: installation, profile: profile, witness: activeWitness)
    }
}

/// Fixture only. The two roots represent separate restore boundaries.
private struct PeerTestStorage: NativeDeviceLinkSecretStorage {
    let url: URL
    private final class Injection: @unchecked Sendable {
        let lock = NSLock()
        var fail = false
    }
    private let injection = Injection()

    func failNextSave() { injection.lock.withLock { injection.fail = true } }

    func load() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
    func save(_ data: Data) throws {
        let fail = injection.lock.withLock {
            defer { injection.fail = false }
            return injection.fail
        }
        if fail { throw NativeMacPeerRecoveryFailure.unavailable }
        try data.write(to: url, options: .atomic)
    }
    func delete() throws { try FileManager.default.removeItem(at: url) }
}

#if DEBUG && !FUSION_RELEASE_BUILD
private actor CountingIdleWebService {
    struct Counts: Sendable {
        var prepare = 0
        var approve = 0
        var status = 0
        var pauseStatus = 0
        var setPause = 0
        var send = 0
        var receive = 0
        var acknowledge = 0
        var revoke = 0

        var total: Int {
            prepare + approve + status + pauseStatus + setPause + send + receive + acknowledge + revoke
        }

        var summary: String {
            "total=\(total)(prep=\(prepare),appr=\(approve),stat=\(status),pstat=\(pauseStatus),setP=\(setPause),send=\(send),recv=\(receive),ack=\(acknowledge),rev=\(revoke))"
        }
    }

    private var stats: [PeerSide: Counts] = [.left: Counts(), .right: Counts()]
    private var paused: [PeerSide: Bool] = [.left: false, .right: false]
    private var revisions: [PeerSide: UInt64] = [.left: 0, .right: 0]
    private var queues: [PeerSide: [NativeMacPeerWebFallbackEvent]] = [.left: [], .right: []]
    private var waiters: [PeerSide: [UUID: CheckedContinuation<Void, Never>]] = [.left: [:], .right: [:]]
    private var nextEventID = 0

    func resetCounts() {
        stats = [.left: Counts(), .right: Counts()]
    }

    func counts(_ side: PeerSide) -> Counts {
        stats[side] ?? Counts()
    }

    func recordPrepare(_ side: PeerSide) -> NativeMacPeerWebFallbackState {
        stats[side, default: Counts()].prepare += 1
        return .pending(expiresAt: Date().addingTimeInterval(3_600))
    }

    func recordApprove(_ side: PeerSide) -> NativeMacPeerWebFallbackState {
        stats[side, default: Counts()].approve += 1
        return .active
    }

    func recordStatus(_ side: PeerSide) -> NativeMacPeerWebFallbackState {
        stats[side, default: Counts()].status += 1
        return .active
    }

    func recordPauseStatus(_ side: PeerSide) -> NativeMacPeerWebPauseStatus {
        stats[side, default: Counts()].pauseStatus += 1
        return .active(view(side))
    }

    func recordSetPause(_ side: PeerSide, paused value: Bool, expectedRevision: UInt64) -> NativeMacPeerWebPauseWriteResult {
        stats[side, default: Counts()].setPause += 1
        let currentRev = revisions[side] ?? 0
        guard expectedRevision == currentRev else { return .conflict(view(side)) }
        paused[side] = value
        revisions[side] = currentRev + 1
        wake(side)
        wake(side.other)
        return .applied(view(side))
    }

    func recordSend(_ side: PeerSide, linkID: String, frame: String) throws -> String {
        stats[side, default: Counts()].send += 1
        if paused[side] == true || paused[side.other] == true {
            throw NativeMacPeerWebPauseError.paused
        }
        nextEventID += 1
        let id = "idle-evt-\(nextEventID)"
        queues[side.other, default: []].append(.init(id: id, linkID: linkID, frame: frame))
        wake(side.other)
        return id
    }

    func recordReceive(_ side: PeerSide, waitMilliseconds: Int) async throws -> [NativeMacPeerWebFallbackEvent] {
        stats[side, default: Counts()].receive += 1
        if paused[side] == true || paused[side.other] == true {
            throw NativeMacPeerWebPauseError.paused
        }
        if let existing = queues[side], !existing.isEmpty {
            return existing
        }
        let waiterID = UUID()
        let waitDuration = Duration.milliseconds(max(waitMilliseconds, 0))
        let sleeper = Task {
            try? await Task.sleep(for: waitDuration)
            await self.wakeWaiter(side, id: waiterID)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if !(queues[side]?.isEmpty ?? true) || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[side, default: [:]][waiterID] = continuation
                }
            }
        } onCancel: {
            sleeper.cancel()
            Task { await self.wakeWaiter(side, id: waiterID) }
        }
        sleeper.cancel()
        try Task.checkCancellation()
        if paused[side] == true || paused[side.other] == true {
            throw NativeMacPeerWebPauseError.paused
        }
        return queues[side] ?? []
    }

    func recordAcknowledge(_ side: PeerSide, id: String) {
        stats[side, default: Counts()].acknowledge += 1
        queues[side]?.removeAll { $0.id == id }
    }

    func recordRevoke(_ side: PeerSide) {
        stats[side, default: Counts()].revoke += 1
        wake(side)
        wake(side.other)
    }

    private func wakeWaiter(_ side: PeerSide, id: UUID) {
        if let cont = waiters[side]?.removeValue(forKey: id) {
            cont.resume()
        }
    }

    private func wake(_ side: PeerSide) {
        let pending = waiters[side] ?? [:]
        waiters[side] = [:]
        for cont in pending.values { cont.resume() }
    }

    private func view(_ side: PeerSide) -> NativeMacPeerWebPauseView {
        .init(local: .init(paused: paused[side] ?? false, revision: revisions[side] ?? 0),
              peer: .init(paused: paused[side.other] ?? false, revision: revisions[side.other] ?? 0))
    }
}

private actor CountingIdleWebClient: NativeMacPeerWebFallbackRelaying {
    nonisolated let binding: NativeDeviceLinkBinding
    nonisolated let installationID: UUID
    nonisolated let isAdvertised = true
    nonisolated let supportsPause = true
    private let service: CountingIdleWebService
    private let side: PeerSide

    init(binding: NativeDeviceLinkBinding, installationID: UUID, service: CountingIdleWebService, side: PeerSide) {
        self.binding = binding
        self.installationID = installationID
        self.service = service
        self.side = side
    }

    func prepare(linkID: String, role: NativeMacPeerWebFallbackRole, ticket: String) async throws -> NativeMacPeerWebFallbackState {
        await service.recordPrepare(side)
    }
    func approve(linkID: String, hostTicket: String, guestTicket: String) async throws -> NativeMacPeerWebFallbackState {
        await service.recordApprove(side)
    }
    func status(linkID: String) async throws -> NativeMacPeerWebFallbackState {
        await service.recordStatus(side)
    }
    func pauseStatus(linkID: String) async throws -> NativeMacPeerWebPauseStatus {
        await service.recordPauseStatus(side)
    }
    func setPause(linkID: String, paused: Bool, expectedRevision: UInt64) async throws -> NativeMacPeerWebPauseWriteResult {
        await service.recordSetPause(side, paused: paused, expectedRevision: expectedRevision)
    }
    func send(linkID: String, frame: String) async throws -> String {
        try await service.recordSend(side, linkID: linkID, frame: frame)
    }
    func receive(linkID: String, waitMilliseconds: Int) async throws -> [NativeMacPeerWebFallbackEvent] {
        try await service.recordReceive(side, waitMilliseconds: waitMilliseconds)
    }
    func acknowledge(linkID: String, id: String) async throws {
        await service.recordAcknowledge(side, id: id)
    }
    func revoke(linkID: String) async throws {
        await service.recordRevoke(side)
    }
}
#endif
