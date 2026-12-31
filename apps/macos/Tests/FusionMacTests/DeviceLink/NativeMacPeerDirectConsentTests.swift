#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeMacPeerDirectConsentTests: XCTestCase {
    func testDefaultsOffAndDeclineLeavesTheSavedLinkUsable() async throws {
        let session = try await NativeMacPeerConsentPreview.prepare()
        defer { session.close() }
        let left = session.cedar
        let right = session.juniper
        XCTAssertEqual(left.consent.state, .off)
        XCTAssertEqual(right.consent.state, .off)
        left.consent.ask()
        right.consent.allow()
        let initially = await session.relay.directFrameCount()
        XCTAssertEqual(initially, 0)
        left.consent.setEnabled(true)
        left.consent.ask()
        try await wait {
            let count = await session.relay.directFrameCount()
            let queued = await session.relay.queuedCount()
            return count == 1 && queued == 0
        }
        XCTAssertEqual(right.consent.state, .off)
        XCTAssertFalse(right.owner.isDirectConnected)
        left.consent.cancel()

        right.consent.setEnabled(true)
        left.consent.ask()
        try await wait { right.consent.state == .request }
        right.consent.decline()
        try await wait { left.consent.state == .declined }
        XCTAssertEqual(right.consent.state, .declined)
        XCTAssertFalse(left.owner.isDirectConnected)
        XCTAssertFalse(right.owner.isDirectConnected)
        let before = await session.relay.outboundCount()
        try await left.owner.send(.listProjects(requestId: "after-decline"))
        let after = await session.relay.outboundCount()
        XCTAssertEqual(after, before + 1)
        let attempts = await session.relay.pairingAttempts
        XCTAssertEqual(attempts, 0)
        XCTAssertNotNil(left.owner.linkedID)
        XCTAssertEqual(left.owner.linkedID, right.owner.linkedID)
    }

    func testMutualConsentExchangesEncryptedAddressesAndDisconnectReturnsToRelay() async throws {
        let session = try await NativeMacPeerConsentPreview.prepare()
        defer { session.close() }
        let left = session.cedar
        let right = session.juniper
        left.consent.setEnabled(true)
        right.consent.setEnabled(true)
        let linked = try XCTUnwrap(left.owner.linkedID)
        left.consent.ask()
        try await wait { right.consent.state == .request }
        let beforeAllow = await session.relay.directFrameCount()
        XCTAssertEqual(beforeAllow, 1)
        XCTAssertFalse(left.owner.isDirectConnected)
        XCTAssertFalse(right.owner.isDirectConnected)

        await session.relay.pauseDelivery()
        right.consent.allow()
        try await wait { await session.relay.directFrameCount() == 2 }
        XCTAssertEqual(right.consent.state, .connecting)
        XCTAssertEqual(left.consent.state, .asking)
        XCTAssertFalse(right.owner.isDirectConnected)
        await session.relay.resumeDelivery()
        try await wait { left.consent.state == .connected && right.consent.state == .connected }
        let frames = await session.relay.frames
        let controls = frames.compactMap { try? NativeMacPeerSessionWire.decode($0) }
            .filter { $0.kind == .direct }
        XCTAssertEqual(controls.count, 3)
        XCTAssertTrue(controls.allSatisfy { frame in
            guard let payload = frame.payload,
                  let bytes = try? NativeDeviceLinkCrypto.decodeBase64url(payload) else { return false }
            return bytes.range(of: Data("127.0.0.1".utf8)) == nil
        })

        let beforeData = await session.relay.outboundCount()
        try await left.owner.send(.listProjects(requestId: "direct"))
        try await right.owner.send(.projects(requestId: "direct", projects: []))
        let afterData = await session.relay.outboundCount()
        XCTAssertEqual(afterData, beforeData)

        right.owner.disconnectDirect()
        try await wait { left.consent.state == .fallback && right.consent.state == .fallback }
        try await left.owner.send(.listProjects(requestId: "usual"))
        let afterFallback = await session.relay.outboundCount()
        XCTAssertEqual(afterFallback, afterData + 1)
        XCTAssertEqual(left.owner.linkedID, linked)
        XCTAssertEqual(right.owner.linkedID, linked)
        let attempts = await session.relay.pairingAttempts
        XCTAssertEqual(attempts, 0)
    }

    func testSimultaneousAsksStillNeedOneExplicitAllowAndEitherMacCanTurnOff() async throws {
        let session = try await NativeMacPeerConsentPreview.prepare()
        defer { session.close() }
        let left = session.cedar
        let right = session.juniper
        left.consent.setEnabled(true)
        right.consent.setEnabled(true)
        await session.relay.pauseDelivery()
        left.consent.ask()
        right.consent.ask()
        try await wait { await session.relay.directFrameCount() == 2 }
        await session.relay.resumeDelivery()
        try await wait { left.consent.state == .request || right.consent.state == .request }
        let approving = left.consent.state == .request ? left : right
        let asking = approving === left ? right : left
        XCTAssertEqual(asking.consent.state, .asking)
        XCTAssertFalse(asking.owner.isDirectConnected)
        XCTAssertFalse(approving.owner.isDirectConnected)
        approving.consent.allow()
        try await wait { asking.consent.state == .connected && approving.consent.state == .connected }

        asking.consent.turnOff()
        try await wait { approving.consent.state == .fallback }
        XCTAssertEqual(asking.consent.state, .turnedOff)
        XCTAssertFalse(asking.consent.isEnabled)
        XCTAssertFalse(asking.owner.isDirectConnected)
        XCTAssertFalse(approving.owner.isDirectConnected)
        XCTAssertNotNil(asking.owner.linkedID)
        XCTAssertEqual(asking.owner.linkedID, approving.owner.linkedID)
    }

    func testCancellingAnAskWhileAllowIsQueuedPreventsTheAddressReplyAndDirectConnection() async throws {
        let session = try await NativeMacPeerConsentPreview.prepare()
        defer { session.close() }
        let left = session.cedar
        let right = session.juniper
        left.consent.setEnabled(true)
        right.consent.setEnabled(true)
        left.consent.ask()
        try await wait { right.consent.state == .request }
        await session.relay.pauseDelivery()
        right.consent.allow()
        try await wait { await session.relay.directFrameCount() == 2 }
        left.consent.cancel()
        await session.relay.resumeDelivery()
        try await wait { right.consent.state == .fallback }
        XCTAssertEqual(left.consent.state, .ready)
        XCTAssertFalse(left.owner.isDirectConnected)
        XCTAssertFalse(right.owner.isDirectConnected)
        let controls = await session.relay.directFrameCount()
        XCTAssertEqual(controls, 3, "Ask, Allow and Cancel are the only control messages.")
        XCTAssertNotNil(left.owner.linkedID)
        XCTAssertEqual(left.owner.linkedID, right.owner.linkedID)
    }

    func testInterruptionEndsConsentAndRequiresNewAskAndAllow() async throws {
        let session = try await NativeMacPeerConsentPreview.prepare()
        defer { session.close() }
        let left = session.cedar
        let right = session.juniper
        left.consent.setEnabled(true)
        right.consent.setEnabled(true)
        left.consent.ask()
        try await wait { right.consent.state == .request }
        right.consent.allow()
        try await wait { left.consent.state == .connected && right.consent.state == .connected }
        left.consent.interrupt()
        XCTAssertEqual(left.consent.state, .fallback)
        XCTAssertFalse(left.owner.isDirectConnected)
        try await wait { right.consent.state == .fallback }
        let controlsBefore = await session.relay.directFrameCount()
        try await left.owner.send(.listProjects(requestId: "after-sleep-or-address-change"))
        let controlsAfter = await session.relay.directFrameCount()
        XCTAssertEqual(controlsAfter, controlsBefore)
        XCTAssertFalse(left.owner.isDirectConnected)
        XCTAssertFalse(right.owner.isDirectConnected)

        left.consent.ask()
        try await wait { right.consent.state == .request }
        XCTAssertFalse(left.owner.isDirectConnected)
        right.consent.allow()
        try await wait { left.consent.state == .connected && right.consent.state == .connected }
        left.consent.turnOff()
        left.consent.interrupt()
        XCTAssertEqual(left.consent.state, .turnedOff)
        XCTAssertFalse(left.owner.isDirectConnected)
    }

    func testAddressEnvelopeRequiresPairedDirectionFreshnessAndLoopback() throws {
        let a = Data(repeating: 17, count: 32)
        let b = Data(repeating: 23, count: 32)
        func material(send: Data, receive: Data) -> NativeDeviceLinkMaterial {
            .init(origin: "https://example.test", accountBinding: "synthetic", linkId: "example",
                  localPublicKey: "left", peerPublicKey: "right", sendKey: send, receiveKey: receive)
        }
        let left = material(send: a, receive: b)
        let right = material(send: b, receive: a)
        let id = UUID()
        let signal = NativeMacPeerDirectSignal(.allow, requestID: id, address: .init(port: 1234))
        let payload = try NativeMacPeerDirectSignalWire.seal(.init(sequence: 1, sentAt: 100_000, signal: signal),
                                                           material: left)
        XCTAssertEqual(try NativeMacPeerDirectSignalWire.open(payload, material: right, now: 100_001).signal, signal)
        XCTAssertThrowsError(try NativeMacPeerDirectSignalWire.open(payload, material: left, now: 100_001))
        XCTAssertThrowsError(try NativeMacPeerDirectSignalWire.open(payload, material: right, now: 130_001))
        let prohibitedAddress = NativeMacPeerDirectSignal(.address, requestID: id,
                                                         address: .init(host: "192.0.2.7", port: 1234))
        XCTAssertThrowsError(try NativeMacPeerDirectSignalWire.seal(
            .init(sequence: 2, sentAt: 100_000, signal: prohibitedAddress), material: left
        ))
        let addressBeforeAllow = NativeMacPeerDirectSignal(.ask, requestID: id, address: .init(port: 1234))
        XCTAssertThrowsError(try NativeMacPeerDirectSignalWire.seal(
            .init(sequence: 2, sentAt: 100_000, signal: addressBeforeAllow), material: left
        ))
    }

    func testIncompleteNegotiationFrameLeavesUsualConnectionAvailable() async throws {
        let session = try await NativeMacPeerConsentPreview.prepare()
        defer { session.close() }
        let owner = session.cedar.owner
        let linked = try XCTUnwrap(owner.linkedID)
        let emptyDirectFrame = NativeDeviceLinkCrypto.base64url(Data([2, 0, 0]))
        try await owner.receive(.frame(id: "incomplete-direct", linkID: linked, frame: emptyDirectFrame))
        XCTAssertEqual(owner.linkedID, linked)
        XCTAssertEqual(session.cedar.consent.state, .off)
        try await owner.send(.listProjects(requestId: "usual-after-incomplete-direct"))
    }

    func testAutomaticDirectBackoffResetsOnWakeAndNetworkChange() async throws {
        let session = try await NativeMacPeerConsentPreview.prepare()
        defer { session.close() }
        let initiator = session.cedar.owner.initiatesAutomaticDirect ? session.cedar.owner : session.juniper.owner
        XCTAssertTrue(initiator.initiatesAutomaticDirect)

        let wakeCenter = NotificationCenter()
        var triggerNetworkChange: (@MainActor () -> Void)?
        var stoppedNetworkMonitor = false
        let consent = NativeMacPeerDirectConsent(
            owner: initiator, localName: "Left", peerName: "Right", approvedByPairing: true,
            wakeNotificationCenter: wakeCenter,
            startNetworkMonitor: { onChange in
                triggerNetworkChange = onChange
                return { stoppedNetworkMonitor = true }
            }
        )
        defer { consent.turnOff() }
        consent.setEnabled(true)

        // 1. First automatic attempt runs immediately and builds backoff (next wait >= 16 s).
        consent.connectAutomaticallyIfReady()
        XCTAssertEqual(consent.state, .asking)

        // Fail the attempt via interrupt() (nearby lifecycle invalidation) -> backoff resets.
        consent.interrupt()
        XCTAssertEqual(consent.state, .fallback)
        consent.connectAutomaticallyIfReady()
        XCTAssertEqual(consent.state, .asking, "Backoff must reset on nearbyLifecycle interrupt")

        // 2. Cancel to .ready (does not reset backoff) -> blocked by backoff until wake notification arrives.
        consent.cancel()
        XCTAssertEqual(consent.state, .ready)
        consent.connectAutomaticallyIfReady()
        XCTAssertEqual(consent.state, .ready, "Backoff must still hold before wake or network change")

        wakeCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        consent.connectAutomaticallyIfReady()
        XCTAssertEqual(consent.state, .asking, "Backoff must reset on NSWorkspace.didWakeNotification")

        // 3. Cancel to .ready again -> blocked by backoff until network change arrives.
        consent.cancel()
        XCTAssertEqual(consent.state, .ready)
        consent.connectAutomaticallyIfReady()
        XCTAssertEqual(consent.state, .ready, "Backoff must still hold before network change")

        triggerNetworkChange?()
        consent.connectAutomaticallyIfReady()
        XCTAssertEqual(consent.state, .asking, "Backoff must reset on network path change")

        consent.turnOff()
        XCTAssertTrue(stoppedNetworkMonitor, "turnOff must stop the network path monitor")
    }

    private func wait(_ predicate: () async -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !(await predicate()) {
            guard ContinuousClock.now < limit else { throw NativeMacPeerLink.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}
#endif
