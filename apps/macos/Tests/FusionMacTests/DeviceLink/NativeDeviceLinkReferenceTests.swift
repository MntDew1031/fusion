import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

#if DEBUG
@MainActor
final class NativeDeviceLinkReferenceTests: XCTestCase {
    func testExpiredSequentialPeerFrameRecoversWithoutPairingOrExecutingRecoveryStart() async throws {
        let clock = ReferenceClock()
        clock.fixedNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let relay = try ReferenceRunRelay()
        relay.fixtureClock = clock
        relay.attachmentBehavior = .available
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        let engine = ReferenceRunEngine()
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, start: { try engine.begin($0, isCurrent: $1) })
        let link = relay.firstLink
        try relay.start("Synthetic work", runID: "before-gap", linkID: link)
        try await waitUntil("original work starts") { engine.runCount == 1 }
        try await waitUntil("original start reaches old peer") {
            relay.sent[link]?.contains(.started(runId: "before-gap")) == true
        }

        // The old peer seals its ordinary next frame. Only the relay loses it;
        // neither peer's counter nor persisted host state is edited.
        relay.holdPhoneFrames = true
        try relay.sendPhone(.listProjects(requestId: "expired-in-relay"), linkID: link)
        clock.fixedNow = try XCTUnwrap(clock.fixedNow) + 600_001
        XCTAssertEqual(relay.expireHeldPhoneFrames(), 1)
        relay.holdPhoneFrames = false
        let recoveryFrame = try relay.sendPhone(.start(runId: "recovery-must-not-start", chatId: "recovery",
            projectId: "primary", mode: .askForApproval, prompt: "Must not execute"), linkID: link)
        try await waitUntil("gap recovery finishes interrupted work") {
            relay.sent[link]?.contains(.finished(runId: "before-gap", reason: .stopped)) == true &&
                relay.sent[link]?.contains(.error(runId: "recovery-must-not-start", code: .deviceOff)) == true
        }
        XCTAssertEqual(engine.runCount, 1)
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertEqual(host.phones.first(where: { $0.id == link })?.connectionStatus, .online)
        XCTAssertFalse(try persistedThreadKeys(vault, linkID: link).contains("primary:recovery"))
        let recovered = try persistedLink(vault, linkID: link)
        XCTAssertEqual((recovered["receiveCounter"] as? NSNumber)?.uint64Value, 4)
        XCTAssertEqual(recovered["receiveIssue"] as? String, "counterGapRecovered")
        XCTAssertFalse(host.statusMessage?.isEmpty ?? true)
        XCTAssertTrue(relay.sent[link]?.contains(.error(runId: "recovery-must-not-start", code: .deviceOff)) == true)

        relay.deliverPhoneFrame(recoveryFrame, linkID: link)
        await relay.waitForDelivery()
        try relay.sendPhone(.start(runId: "recovery-must-not-start", chatId: "recovery",
            projectId: "primary", mode: .askForApproval, prompt: "Re-encoded request must not execute"), linkID: link)
        try relay.sendPhone(.listProjects(requestId: "after-gap"), linkID: link)
        try await waitUntil("old peer's next sequential frame works without repair") {
            relay.sent[link]?.last == .projects(requestId: "after-gap",
                projects: [.init(id: "primary", name: "Fixture")])
        }
        XCTAssertEqual(engine.runCount, 1)
        XCTAssertEqual((try persistedLink(vault, linkID: link)["receiveCounter"] as? NSNumber)?.uint64Value, 6)
        XCTAssertFalse(relay.sent[link]?.contains(.started(runId: "recovery-must-not-start")) == true)

        // Reconstruct the host and transport with the exact durable counters.
        host.disconnectFixture()
        let resumed = ReferenceRunRelay(replacing: relay, sessionID: relay.binding.sessionID)
        resumed.fixtureClock = clock
        resumed.attachmentBehavior = .available
        let reopened = makeHost(vault, clock)
        defer { reopened.disconnectFixture() }
        try reopened.useFixture(relay: resumed, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, start: { try engine.begin($0, isCurrent: $1) })
        resumed.deliverPhoneFrame(recoveryFrame, linkID: link)
        await resumed.waitForDelivery()
        try resumed.sendPhone(.listProjects(requestId: "after-relaunch"), linkID: link)
        try await waitUntil("recovered counter survives relaunch") {
            resumed.sent[link]?.last == .projects(requestId: "after-relaunch",
                projects: [.init(id: "primary", name: "Fixture")])
        }
        XCTAssertEqual(engine.runCount, 1)
        XCTAssertEqual((try persistedLink(vault, linkID: link)["receiveCounter"] as? NSNumber)?.uint64Value, 7)
        try resumed.start("Fresh user request", runID: "fresh-after-recovery", linkID: link)
        try await waitUntil("fresh work is allowed on original recovered link") { engine.runCount == 2 }
        try resumed.sendPhone(.stop(runId: "fresh-after-recovery"), linkID: link)
        try await waitUntil("fresh synthetic work stopped") { engine.stopCount == 2 }
    }

    func testIntactLegacyGapQuarantineRecoversOriginalSavedLinkWithoutPairing() async throws {
        let clock = ReferenceClock()
        clock.fixedNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let relay = try ReferenceRunRelay()
        relay.fixtureClock = clock
        relay.attachmentBehavior = .available
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let link = relay.firstLink
        relay.holdPhoneFrames = true
        try relay.sendPhone(.listProjects(requestId: "lost-before-upgrade"), linkID: link)
        clock.fixedNow = try XCTUnwrap(clock.fixedNow) + 600_001
        XCTAssertEqual(relay.expireHeldPhoneFrames(), 1)
        relay.holdPhoneFrames = false
        // Old Mac builds persisted only this boolean, without a reason field.
        try rewritePersistedLink(vault, linkID: link) { $0["quarantined"] = true }
        let before = try persistedLink(vault, linkID: link)
        XCTAssertNil(before["quarantineReason"])
        let host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        var starts = 0
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
            starts += 1
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        try relay.sendPhone(.listProjects(requestId: "recover-saved-link"), linkID: link)
        try await waitUntil("legacy quarantine recovers using intact saved material") {
            host.phones.first(where: { $0.id == link })?.connectionStatus == .online
        }
        try relay.sendPhone(.listProjects(requestId: "after-legacy-recovery"), linkID: link)
        try await waitUntil("recovered legacy peer receives fresh authenticated reply") {
            relay.sent[link]?.last == .projects(requestId: "after-legacy-recovery", projects: [])
        }
        let after = try persistedLink(vault, linkID: link)
        XCTAssertEqual(after["material"] as? NSDictionary, before["material"] as? NSDictionary)
        XCTAssertEqual(after["session"] as? String, before["session"] as? String)
        XCTAssertNotEqual(after["quarantined"] as? Bool, true)
        XCTAssertEqual(after["receiveIssue"] as? String, "counterGapRecovered")
        XCTAssertEqual(host.pairingState, .idle)
        XCTAssertEqual((after["receiveCounter"] as? NSNumber)?.uint64Value, 4)
        XCTAssertEqual(starts, 0)
    }

    func testLegacyQuarantineNeverRecoversWithDifferentKeyOrAccount() async throws {
        for mismatch in ["receiveKey", "accountBinding", "origin"] {
            let relay = try ReferenceRunRelay()
            relay.attachmentBehavior = .available
            let vault = ReferenceKeyStore()
            try relay.seed(vault)
            let link = relay.firstLink
            try rewritePersistedLink(vault, linkID: link) { record in
                record["quarantined"] = true
                var material = try XCTUnwrap(record["material"] as? [String: Any])
                switch mismatch {
                case "receiveKey": material[mismatch] = Data(repeating: 99, count: 32).base64EncodedString()
                case "accountBinding":
                    material[mismatch] = NativeDeviceLinkCrypto.accountBinding(
                        issuer: relay.binding.issuer.rawValue, ownerID: "different-owner")
                default: material[mismatch] = "https://different.example.test"
                }
                record["material"] = material
            }
            let before = try persistedLink(vault, linkID: link)
            let host = makeHost(vault, ReferenceClock())
            defer { host.disconnectFixture() }
            var starts = 0
            try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
                starts += 1
                throw NativePhoneRunAdmissionError(.deviceOff)
            })
            try relay.sendPhone(.start(runId: "wrong-scope", chatId: "wrong", projectId: "primary",
                mode: .askForApproval, prompt: "Must not execute"), linkID: link)
            try relay.sendPhone(.listProjects(requestId: "wrong-scope-list"), linkID: link)
            try await waitUntil("mismatched frames inspected") { relay.deliveredFrames == 2 }
            let after = try persistedLink(vault, linkID: link)
            XCTAssertEqual(starts, 0, mismatch)
            XCTAssertTrue(relay.sent[link, default: []].isEmpty, mismatch)
            XCTAssertEqual(after["quarantined"] as? Bool, true, mismatch)
            XCTAssertEqual(after["material"] as? NSDictionary, before["material"] as? NSDictionary, mismatch)
            XCTAssertEqual((after["receiveCounter"] as? NSNumber)?.uint64Value, 1, mismatch)
            XCTAssertNotEqual(host.phones.first(where: { $0.id == link })?.connectionStatus, .online, mismatch)
            host.disconnectFixture()
        }
    }

    func testRetainedDamagedFrameDoesNotBlockAuthenticatedSuccessors() async throws {
        let clock = ReferenceClock()
        clock.holdReceiveReplay = true
        clock.fixedNow = clock.now
        let relay = try ReferenceRunRelay()
        relay.fixtureClock = clock
        relay.attachmentBehavior = .available
        relay.retainPhoneDeliveries = true
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        let link = relay.firstLink
        relay.holdPhoneFrames = true
        let original = try relay.sendPhone(.listProjects(requestId: "damaged"), linkID: link)
        var damaged = try NativeDeviceLinkCrypto.decodeBase64url(original)
        damaged[damaged.startIndex] ^= 1
        relay.holdPhoneFrames = false
        let delivery = relay.deliverPhoneFrame(NativeDeviceLinkCrypto.base64url(damaged), linkID: link)
        try await waitUntil("damaged delivery is seen") { relay.deliveredFrames == 1 }
        for _ in 0..<5 { relay.redeliverRetainedPhoneFrames() }
        try await waitUntil("same damaged delivery is seen repeatedly") { relay.deliveredFrames == 6 }
        XCTAssertEqual(host.phones.first(where: { $0.id == link })?.connectionStatus, .online)
        XCTAssertEqual((try persistedLink(vault, linkID: link)["receiveCounter"] as? NSNumber)?.uint64Value, 1)
        XCTAssertEqual(relay.retainedPhoneIDs, [delivery])
        XCTAssertEqual(relay.streamOpenings, 1)

        clock.fixedNow = try XCTUnwrap(clock.fixedNow) + 600_001
        try relay.sendPhone(.listProjects(requestId: "past-damaged"), linkID: link)
        try relay.sendPhone(.listProjects(requestId: "after-recovery"), linkID: link)
        try await finishReceiveWait(host, relay, vault, clock, at: 1)
        try await waitUntil("both authenticated successors work") {
            relay.sent[link]?.suffix(2) == [.projects(requestId: "past-damaged", projects: []),
                                           .projects(requestId: "after-recovery", projects: [])]
        }
        XCTAssertEqual(host.phones.first(where: { $0.id == link })?.connectionStatus, .online)
        XCTAssertEqual((try persistedLink(vault, linkID: link)["receiveCounter"] as? NSNumber)?.uint64Value, 4)
        try await waitUntil("the two successors and covered damaged row are acknowledged") { relay.retainedPhoneIDs.isEmpty }
        XCTAssertTrue(relay.retainedPhoneIDs.isEmpty, "Superseded retained delivery still consumes relay capacity")
    }

    func testRetainedGapBeyondReceiveWindowShowsPairAgainWithoutDroppingQueue() async throws {
        let clock = ReferenceClock()
        clock.fixedNow = clock.now
        let relay = try ReferenceRunRelay()
        relay.fixtureClock = clock
        relay.attachmentBehavior = .available
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let link = relay.firstLink
        let original = try persistedLink(vault, linkID: link)
        relay.holdPhoneFrames = true
        for index in 0..<NativeDeviceLinkEnvelope.maximumCounterGap {
            try relay.sendPhone(.listProjects(requestId: "expired-\(index)"), linkID: link)
        }
        clock.fixedNow = try XCTUnwrap(clock.fixedNow) + 600_001
        XCTAssertEqual(relay.expireHeldPhoneFrames(), 64)
        try relay.sendPhone(.listProjects(requestId: "expired-next"), linkID: link)
        clock.fixedNow = try XCTUnwrap(clock.fixedNow) + 600_001
        XCTAssertEqual(relay.expireHeldPhoneFrames(), 1)
        relay.holdPhoneFrames = false
        relay.retainPhoneDeliveries = true
        let host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })

        try relay.sendPhone(.listProjects(requestId: "beyond-window-first"), linkID: link)
        try await waitUntil("first out-of-window frame") { relay.deliveredFrames == 1 }
        XCTAssertEqual(host.phones.first(where: { $0.id == link })?.connectionStatus, .online)
        for index in 2...8 {
            try relay.sendPhone(.listProjects(requestId: "beyond-window-\(index)"), linkID: link)
        }
        try await waitUntil("all retained deliveries are seen") { relay.deliveredFrames == 8 }
        XCTAssertEqual(host.phones.first(where: { $0.id == link })?.connectionStatus, .needsPairing)
        XCTAssertEqual(host.phones.first(where: { $0.id == link })?.status, "Pair again")
        XCTAssertEqual(relay.retainedPhoneIDs.count, 8)
        XCTAssertEqual(relay.streamOpenings, 1)
        let after = try persistedLink(vault, linkID: link)
        XCTAssertEqual((after["receiveCounter"] as? NSNumber)?.uint64Value, 1)
        XCTAssertEqual(after["material"] as? NSDictionary, original["material"] as? NSDictionary)
    }

    func testRepeatedDamagedBytesUseOneCounterAndNeverForcePairAgain() async throws {
        let clock = ReferenceClock()
        clock.holdReceiveReplay = true
        clock.fixedNow = clock.now
        let relay = try ReferenceRunRelay()
        relay.fixtureClock = clock
        relay.attachmentBehavior = .available
        relay.retainPhoneDeliveries = true
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        let link = relay.firstLink
        relay.holdPhoneFrames = true
        let original = try relay.sendPhone(.listProjects(requestId: "damaged"), linkID: link)
        relay.holdPhoneFrames = false
        var bytes = try NativeDeviceLinkCrypto.decodeBase64url(original)
        bytes[bytes.startIndex] ^= 1
        let damaged = NativeDeviceLinkCrypto.base64url(bytes)
        // The sender lost the first send response and posted the same sealed bytes again.
        relay.deliverPhoneFrame(damaged, linkID: link)
        relay.deliverPhoneFrame(damaged, linkID: link)
        try relay.sendPhone(.listProjects(requestId: "good"), linkID: link)
        try await waitUntil("the three original deliveries have been inspected") { relay.deliveredFrames == 3 }
        try await finishReceiveWait(host, relay, vault, clock, at: 1)
        try await waitUntil("good frame answered") {
            relay.sent[link]?.contains(.projects(requestId: "good", projects: [])) == true
        }
        XCTAssertEqual(relay.deliveredFrames, 3, "Expiry does not require relay redelivery")
        try await waitUntil("the successor and both damaged copies are acknowledged") { relay.retainedPhoneIDs.isEmpty }
        XCTAssertTrue(relay.retainedPhoneIDs.isEmpty, "Both copies used the one skipped counter")
        XCTAssertEqual((try persistedLink(vault, linkID: link)["receiveCounter"] as? NSNumber)?.uint64Value, 3)

        try await reconnectThreeTimes(host, relay, clock)
        XCTAssertEqual(host.phones.first(where: { $0.id == link })?.connectionStatus, .online)
    }

    func testLeftoverOutsideAnyGapStaysQueuedWithoutForcingPairAgain() async throws {
        let clock = ReferenceClock()
        clock.holdReceiveReplay = true
        clock.fixedNow = clock.now
        let relay = try ReferenceRunRelay()
        relay.fixtureClock = clock
        relay.attachmentBehavior = .available
        relay.retainPhoneDeliveries = true
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let link = relay.firstLink
        let host = makeHost(vault, clock)
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        // No counter is missing, so nothing proves this row is safe to discard.
        let leftover = relay.deliverPhoneFrame(NativeDeviceLinkCrypto.base64url(Data(repeating: 9, count: 80)), linkID: link)
        try relay.sendPhone(.listProjects(requestId: "good"), linkID: link)
        try await waitUntil("good frame answered") {
            relay.sent[link]?.contains(.projects(requestId: "good", projects: [])) == true
        }
        try await reconnectThreeTimes(host, relay, clock)
        XCTAssertEqual(host.phones.first(where: { $0.id == link })?.connectionStatus, .online,
                       "The link authenticated a frame after this row")
        XCTAssertEqual(relay.retainedPhoneIDs, [leftover])
        host.disconnectFixture()

        // The leftover is still known after a relaunch.
        let nextRelay = try ReferenceRunRelay(replacing: relay, sessionID: relay.binding.sessionID)
        nextRelay.fixtureClock = clock
        nextRelay.attachmentBehavior = .available
        nextRelay.retainPhoneDeliveries = true
        let reopened = makeHost(vault, clock)
        defer { reopened.disconnectFixture() }
        try reopened.useFixture(relay: nextRelay, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        let again = nextRelay.deliverPhoneFrame(NativeDeviceLinkCrypto.base64url(Data(repeating: 9, count: 80)), linkID: link)
        try await reconnectThreeTimes(reopened, nextRelay, clock)
        XCTAssertEqual(reopened.phones.first(where: { $0.id == link })?.connectionStatus, .online)

        // It must not hide a later gap, or stop that gap from clearing its own damaged row.
        nextRelay.holdPhoneFrames = true
        let lost = try nextRelay.sendPhone(.listProjects(requestId: "lost"), linkID: link)
        nextRelay.holdPhoneFrames = false
        let damaged = (lost.first == "A" ? "B" : "A") + String(lost.dropFirst())
        let covered = nextRelay.deliverPhoneFrame(damaged, linkID: link)
        try nextRelay.sendPhone(.listProjects(requestId: "after"), linkID: link)
        try await finishReceiveWait(reopened, nextRelay, vault, clock, at: 2)
        try await waitUntil("later gap recovers") {
            nextRelay.sent[link]?.contains(.projects(requestId: "after", projects: [])) == true
        }
        try await waitUntil("only the covered row is discarded") { nextRelay.retainedPhoneIDs == [again] }
        XCTAssertFalse(nextRelay.retainedPhoneIDs.contains(covered))

        // New unreadable frames still surface a genuinely stuck link.
        for value in 20...22 {
            nextRelay.deliverPhoneFrame(NativeDeviceLinkCrypto.base64url(Data(repeating: UInt8(value), count: 80)), linkID: link)
        }
        try await waitUntil("stuck link asks for pairing") {
            reopened.phones.first(where: { $0.id == link })?.connectionStatus == .needsPairing
        }
        XCTAssertEqual(nextRelay.retainedPhoneIDs.count, 4)
    }

    private func finishReceiveWait(_ host: NativeDeviceLinkHost, _ relay: ReferenceRunRelay,
                                   _ vault: ReferenceKeyStore, _ clock: ReferenceClock, at counter: UInt64) async throws {
        let originalIDs = relay.retainedPhoneIDs
        let link = relay.firstLink
        try await waitUntil("the newer phone frames are held") { clock.waitingForReceiveReplay }
        XCTAssertEqual((try persistedLink(vault, linkID: link)["receiveCounter"] as? NSNumber)?.uint64Value, counter)
        XCTAssertEqual(relay.retainedPhoneIDs, originalIDs)
        clock.holdReceiveReplay = false
        try await waitUntil("the resend notice appears after the receive wait") {
            host.statusMessage == "A phone message may need to be sent again."
        }
    }

    /// Each round is long enough apart to count toward the repair advisory.
    private func reconnectThreeTimes(_ host: NativeDeviceLinkHost, _ relay: ReferenceRunRelay,
                                     _ clock: ReferenceClock) async throws {
        for _ in 0..<3 {
            // Replacing a stream before it is read would go unnoticed by the host.
            try await waitUntil("current stream is being read") {
                relay.streamOpenings > 0 && relay.streamsReading == relay.streamOpenings
            }
            clock.fixedNow = try XCTUnwrap(clock.fixedNow) + 6_000
            let opened = relay.streamOpenings
            let handled = relay.deliveredFrames + relay.retainedPhoneIDs.count
            relay.reconnectRetainingPhoneFrames()
            try await waitUntil("stream reopened and rows seen") {
                relay.streamOpenings == opened + 1 && relay.streamsReading == opened + 1 &&
                    relay.deliveredFrames >= handled
            }
        }
    }

    private func persistedLink(_ vault: ReferenceKeyStore, linkID: String) throws -> [String: Any] {
        let data = try XCTUnwrap(vault.load())
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let links = try XCTUnwrap(state["links"] as? [String: Any])
        return try XCTUnwrap(links[linkID] as? [String: Any])
    }

    private func rewritePersistedLink(_ vault: ReferenceKeyStore, linkID: String,
                                      update: (inout [String: Any]) throws -> Void) throws {
        let data = try XCTUnwrap(vault.load())
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var links = try XCTUnwrap(state["links"] as? [String: Any])
        var link = try XCTUnwrap(links[linkID] as? [String: Any])
        try update(&link)
        links[linkID] = link
        state["links"] = links
        try vault.save(JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]))
    }

    func testSessionMoveRequiresProofThenResumesCountersAcrossRelaunch() async throws {
        let original = try ReferenceRunRelay()
        original.attachmentBehavior = .available
        let vault = ReferenceKeyStore()
        try original.seed(vault)
        let host = makeHost(vault, ReferenceClock())
        defer { host.disconnectFixture() }
        try host.useFixture(relay: original, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        try original.sendPhone(.listProjects(requestId: "original"), linkID: original.firstLink)
        try await waitUntil("original session pins the signer and answers") {
            original.sent[original.firstLink]?.count == 1 && original.lastSigningKey != nil
        }

        let replacement = ReferenceRunRelay(replacing: original)
        let reopened = makeHost(vault, ReferenceClock())
        host.disconnectFixture()
        defer { reopened.disconnectFixture() }
        try reopened.useFixture(relay: replacement, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        try await waitUntil("a legacy response does not authorize the replacement session") {
            replacement.attachmentAttempts >= 2 && reopened.phones.allSatisfy { $0.status == "Reconnecting…" }
        }
        try replacement.sendPhone(.listProjects(requestId: "unverified"), linkID: replacement.firstLink)
        try await waitUntil("the blocked frame was delivered") { replacement.deliveredFrames == 1 }
        XCTAssertTrue(replacement.sent.isEmpty)
        XCTAssertEqual(reopened.phones.count, 2)

        // Recreate the relay connection without advancing either sequencer
        // for the buffered, unacknowledged frame from the suspended stream.
        reopened.disconnectFixture()
        let attached = ReferenceRunRelay(replacing: original, sessionID: replacement.binding.sessionID)
        attached.attachmentBehavior = .available
        attached.failNextAttachment = true
        try reopened.useFixture(relay: attached, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        try await waitUntil("transient failure retries before proof moves the links and restarts the stream") {
            attached.streamOpenings >= 3 && reopened.phones.count == 2 &&
                reopened.phones.allSatisfy { $0.status == nil }
        }
        XCTAssertEqual(attached.lastSigningKey, original.lastSigningKey)
        try attached.sendPhone(.listProjects(requestId: "reattached"), linkID: attached.firstLink)
        try await waitUntil("the reattached stream answers at the original counter") {
            attached.sent[attached.firstLink]?.last == .projects(requestId: "reattached", projects: [])
        }
    }

    func testAbsentInventoryPreservesLinksUntilAnAuthoritativeRevocation() async throws {
        let relay = try ReferenceRunRelay()
        relay.hideInventory = true
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, ReferenceClock())
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        try await waitUntil("legacy omission keeps the confirmed rows") {
            relay.attachmentAttempts >= 2 && host.phones.count == 2 &&
                host.phones.allSatisfy { $0.status == "Reconnecting…" }
        }
        relay.revokeFromStream(relay.firstLink)
        try await waitUntil("an authoritative event removes only its exact row") {
            host.phones.map(\.id) == [relay.secondLink]
        }
    }

    func testModelAdvertisementOnlyReachesAnOptedInPhone() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, ReferenceClock())
        defer { host.disconnectFixture() }
        let local = NativeDeviceLinkBody.Model(id: "fixture-local", name: "Fixture Local", provider: "custom")
        let subscription = NativeDeviceLinkBody.Model(id: "fixture-codex", name: "Fixture Codex", provider: "codex")
        var currentModels = [local, subscription]
        let engine = ReferenceRunEngine()
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, models: {
            .init(models: currentModels, defaultModelID: local.id)
        }, start: { try engine.begin($0, isCurrent: $1) })
        let modernLink = relay.firstLink
        let legacyLink = relay.secondLink
        let markedRequest = "models-v1_00000000-0000-4000-8000-000000000078"
        let legacyRequest = "00000000-0000-4000-8000-000000000013"
        let projects = [NativeDeviceLinkBody.Project(id: "primary", name: "Fixture")]

        try relay.sendPhone(.listModels(requestId: "premature"), linkID: modernLink)
        await relay.waitForDelivery()
        XCTAssertNil(relay.sent[modernLink])
        try relay.sendPhone(.listProjects(requestId: markedRequest), linkID: modernLink)
        try await waitUntil("opt-in model advertisement") {
            relay.sent[modernLink] == [.projects(requestId: markedRequest, projects: projects, supportsModels: true)]
        }
        try relay.sendPhone(.listProjects(requestId: legacyRequest), linkID: legacyLink)
        try await waitUntil("legacy projects response has the old shape") {
            relay.sent[legacyLink] == [.projects(requestId: legacyRequest, projects: projects)]
        }
        try relay.sendPhone(.listModels(requestId: "must-not-reply"), linkID: legacyLink)
        await relay.waitForDelivery()
        XCTAssertEqual(relay.sent[legacyLink], [.projects(requestId: legacyRequest, projects: projects)])
        try relay.sendPhone(.listModels(requestId: "models-78o"), linkID: modernLink)
        try await waitUntil("selected default and configured subscription are sent only when requested") {
            relay.sent[modernLink]?.last == .models(requestId: "models-78o", models: [local, subscription],
                                                   defaultModelId: local.id)
        }
        currentModels = [subscription]
        try relay.sendPhone(.listModels(requestId: "refreshed"), linkID: modernLink)
        try await waitUntil("fresh inventory omits models that were removed") {
            relay.sent[modernLink]?.last == .models(requestId: "refreshed", models: [subscription], defaultModelId: nil)
        }

        try relay.start("Synthetic legacy run", runID: "legacy-run", linkID: legacyLink)
        try await waitUntil("legacy start after modern negotiation") {
            relay.sent[legacyLink]?.contains(.started(runId: "legacy-run")) == true
        }
        engine.approval(UUID())
        try await waitUntil("legacy phone receives an approval") { relay.approvalID(linkID: legacyLink) != nil }
        let approval = try XCTUnwrap(relay.approvalID(linkID: legacyLink))
        try relay.sendPhone(.decision(runId: "legacy-run", approvalId: approval, allow: true), linkID: legacyLink)
        try await waitUntil("legacy phone receives its approval result") {
            relay.sent[legacyLink]?.contains(.approvalResult(runId: "legacy-run", approvalId: approval, allow: true)) == true
        }
    }

    func testModelChoiceReachesTheRunAndMissingChoiceUsesTheDefault() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, ReferenceClock())
        defer { host.disconnectFixture() }
        let local = NativeDeviceLinkBody.Model(id: "fixture-local", name: "Fixture Local", provider: "custom")
        let subscription = NativeDeviceLinkBody.Model(id: "fixture-codex", name: "Fixture Codex", provider: "codex")
        var requests: [NativePhoneRunRequest] = []
        let engine = ReferenceRunEngine()
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, models: {
            .init(models: [local, subscription], defaultModelID: local.id)
        }, start: { request, isCurrent in
            requests.append(request)
            var handle = try engine.begin(request, isCurrent: isCurrent)
            handle.modelName = request.modelID == subscription.id ? subscription.name : local.name
            return handle
        })
        let link = relay.firstLink
        try relay.sendPhone(.start(runId: "unnegotiated", chatId: "chat", projectId: "primary",
                                   mode: .askForApproval, prompt: "fixture", modelId: subscription.id), linkID: link)
        await relay.waitForDelivery()
        XCTAssertTrue(requests.isEmpty)
        let marked = "models-v1_00000000-0000-4000-8000-000000000078"
        try relay.sendPhone(.listProjects(requestId: marked), linkID: link)
        await relay.waitForDelivery()
        try relay.sendPhone(.start(runId: "explicit", chatId: "chat", projectId: "primary",
                                   mode: .askForApproval, prompt: "fixture", modelId: subscription.id), linkID: link)
        try await waitUntil("explicit model run") { host.visibleRuns.first?.id == "explicit" }
        XCTAssertEqual(requests.map(\.modelID), [subscription.id])
        XCTAssertEqual(host.visibleRuns.first?.modelName, subscription.name)
        try relay.sendPhone(.stop(runId: "explicit"), linkID: link)
        try await waitUntil("explicit model run stops") { host.visibleRuns.isEmpty }

        try relay.start("Synthetic default run", runID: "default", linkID: link)
        try await waitUntil("legacy default path starts") { host.visibleRuns.first?.id == "default" }
        XCTAssertEqual(requests.count, 2)
        XCTAssertNil(requests.last?.modelID)
        XCTAssertEqual(host.visibleRuns.first?.modelName, local.name)
    }

    func testUnavailableDefaultModelRejectsStartWithNegotiatedErrorCode() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, ReferenceClock())
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.modelUnavailable)
        })
        let link = relay.firstLink
        try relay.start("Fixture", runID: "legacy-default", linkID: link)
        try await waitUntil("legacy phone receives its supported error") {
            relay.sent[link]?.contains(.error(runId: "legacy-default", code: .deviceOff)) == true
        }

        let discovery = "models-v1_00000000-0000-4000-8000-000000000078"
        try relay.sendPhone(.listProjects(requestId: discovery), linkID: link)
        await relay.waitForDelivery()
        try relay.start("Fixture", runID: "unavailable-default", linkID: link)
        try await waitUntil("negotiated phone receives model_unavailable") {
            relay.sent[link]?.contains(.error(runId: "unavailable-default", code: .modelUnavailable)) == true
        }
        XCTAssertFalse(relay.sent[link]?.contains(.started(runId: "unavailable-default")) == true)
        XCTAssertFalse(relay.sent[link]?.contains(.finished(runId: "unavailable-default", reason: .failed)) == true)
        XCTAssertTrue(host.visibleRuns.isEmpty)
    }

    func testStartReceiptWindowAcceptsFreshAndInclusiveThirtySecondAndFiveSecondBounds() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let clock = ReferenceClock()
        clock.fixedNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        let engine = ReferenceRunEngine()
        var attempts: [String] = []
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, start: { request, isCurrent in
            attempts.append(request.id)
            return try engine.begin(request, isCurrent: isCurrent)
        })
        let link = relay.firstLink
        for (runID, age) in [("fresh", Int64(0)), ("old-boundary", 30_000), ("future-boundary", -5_000)] {
            try relay.sendPhone(.start(runId: runID, chatId: runID, projectId: "primary",
                                       mode: .askForApproval, prompt: "fixture"),
                                linkID: link, timestamp: try XCTUnwrap(clock.fixedNow) - age)
            try await waitUntil("\(runID) is admitted") {
                relay.sent[link]?.contains(.started(runId: runID)) == true
            }
            XCTAssertEqual(attempts.last, runID)
            try relay.sendPhone(.stop(runId: runID), linkID: link)
            try await waitUntil("\(runID) stops") { host.visibleRuns.isEmpty }
        }
        XCTAssertEqual(attempts, ["fresh", "old-boundary", "future-boundary"])
    }

    func testExpiredNegotiatedStartConsumesCounterAndSameFrameReplayIsSilent() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let clock = ReferenceClock()
        clock.fixedNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        var attempts = 0
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, start: { _, _ in
            attempts += 1
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        let link = relay.firstLink
        let discovery = "models-v1_00000000-0000-4000-8000-000000000078"
        try relay.sendPhone(.listProjects(requestId: discovery), linkID: link)
        try await waitUntil("model feature is negotiated") {
            relay.sent[link]?.contains(.projects(requestId: discovery,
                projects: [.init(id: "primary", name: "Fixture")], supportsModels: true)) == true
        }
        let frame = try relay.sendPhone(.start(runId: "expired", chatId: "expired", projectId: "primary",
                                               mode: .askForApproval, prompt: "fixture"),
                                        linkID: link, timestamp: try XCTUnwrap(clock.fixedNow) - 30_001)
        try await waitUntil("expired start has a negotiated error") {
            relay.sent[link]?.contains(.error(runId: "expired", code: .startExpired)) == true
        }
        XCTAssertEqual(attempts, 0)
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertFalse(try persistedThreadKeys(vault, linkID: link).contains("primary:expired"))
        let replies = relay.sent[link]
        relay.deliverPhoneFrame(frame, linkID: link)
        await relay.waitForDelivery()
        XCTAssertEqual(relay.sent[link], replies)
        try relay.sendPhone(.listProjects(requestId: "after-expired"), linkID: link)
        try await waitUntil("next counter works after expired start") {
            relay.sent[link]?.last == .projects(requestId: "after-expired",
                projects: [.init(id: "primary", name: "Fixture")])
        }
        XCTAssertEqual(attempts, 0)
    }

    func testFutureExpiredLegacyStartUsesDeviceOffAndAdmittedRunIDStaysSilent() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let clock = ReferenceClock()
        clock.fixedNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        let engine = ReferenceRunEngine()
        var attempts: [String] = []
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, start: { request, isCurrent in
            attempts.append(request.id)
            return try engine.begin(request, isCurrent: isCurrent)
        })
        let link = relay.firstLink
        try relay.sendPhone(.start(runId: "too-far-future", chatId: "future", projectId: "primary",
                                   mode: .askForApproval, prompt: "fixture"),
                            linkID: link, timestamp: try XCTUnwrap(clock.fixedNow) + 5_001)
        try await waitUntil("legacy future start has supported error") {
            relay.sent[link]?.contains(.error(runId: "too-far-future", code: .deviceOff)) == true
        }
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertFalse(try persistedThreadKeys(vault, linkID: link).contains("primary:future"))

        try relay.sendPhone(.start(runId: "admitted", chatId: "admitted", projectId: "primary",
                                   mode: .askForApproval, prompt: "fixture"), linkID: link)
        try await waitUntil("fresh run is admitted") {
            relay.sent[link]?.contains(.started(runId: "admitted")) == true
        }
        let replies = relay.sent[link]
        try relay.sendPhone(.start(runId: "admitted", chatId: "admitted", projectId: "primary",
                                   mode: .askForApproval, prompt: "fixture"),
                            linkID: link, timestamp: try XCTUnwrap(clock.fixedNow) - 30_001)
        await relay.waitForDelivery()
        XCTAssertEqual(relay.sent[link], replies)
        XCTAssertEqual(attempts, ["admitted"])
        try relay.sendPhone(.stop(runId: "admitted"), linkID: link)
        try await waitUntil("admitted run stops") { host.visibleRuns.isEmpty }
    }

    func testRemovedModelRefusesAdmissionBeforeAndDuringPreparation() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, ReferenceClock())
        defer { host.disconnectFixture() }
        let model = NativeDeviceLinkBody.Model(id: "fixture-codex", name: "Fixture Codex", provider: "codex")
        var currentModels = [model]
        var suspended: CheckedContinuation<Void, Never>?
        var attempts = 0
        var begins = 0
        var stops = 0
        defer { suspended?.resume() }
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Fixture", isAllowed: true)]
        }, models: {
            .init(models: currentModels, defaultModelID: model.id)
        }, start: { _, _ in
            attempts += 1
            await withCheckedContinuation { suspended = $0 }
            return .init(threadID: UUID(), events: AsyncStream { $0.finish() }, decide: { _, _ in },
                         stop: { stops += 1 }, begin: { begins += 1 })
        })
        let link = relay.firstLink
        let marked = "models-v1_00000000-0000-4000-8000-000000000078"
        try relay.sendPhone(.listProjects(requestId: marked), linkID: link)
        await relay.waitForDelivery()
        try relay.sendPhone(.listModels(requestId: "list"), linkID: link)
        try await waitUntil("model is listed") {
            relay.sent[link]?.last == .models(requestId: "list", models: [model], defaultModelId: model.id)
        }
        func start(_ runID: String) throws {
            try relay.sendPhone(.start(runId: runID, chatId: "chat", projectId: "primary",
                                       mode: .askForApproval, prompt: "fixture", modelId: model.id), linkID: link)
        }
        currentModels = []
        try start("removed-before")
        try await waitUntil("stale model admission error") {
            relay.sent[link]?.contains(.error(runId: "removed-before", code: .modelUnavailable)) == true
        }
        XCTAssertEqual(attempts, 0)
        currentModels = [model]
        try start("removed-during")
        try await waitUntil("run preparation suspends") { suspended != nil }
        currentModels = []
        let resume = suspended
        suspended = nil
        resume?.resume()
        try await waitUntil("late model removal before execution") {
            relay.sent[link]?.contains(.error(runId: "removed-during", code: .modelUnavailable)) == true
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(begins, 0)
        XCTAssertTrue(host.visibleRuns.isEmpty)
    }

    func testDisablingStopsLocallyAndDeliversStoppedFrameWithoutReenabling() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let clock = ReferenceClock()
        clock.holdReplyFlushes = true
        let host = makeHost(vault, clock)
        defer { clock.holdReplyFlushes = false; host.disconnectFixture() }
        let engine = ReferenceRunEngine()
        let pendingRun = "disable-during-admission"
        var pendingAdmission: CheckedContinuation<Void, Never>?
        var pendingBegins = 0
        var pendingStops = 0
        defer { pendingAdmission?.resume() }
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Synthetic project", isAllowed: true)]
        }, start: { request, isCurrent in
            if request.id == pendingRun {
                await withCheckedContinuation { pendingAdmission = $0 }
                return .init(threadID: UUID(), events: AsyncStream { $0.finish() }, decide: { _, _ in },
                    stop: { pendingStops += 1 }, begin: { pendingBegins += 1 })
            }
            return try engine.begin(request, isCurrent: isCurrent)
        })
        await host.refreshProjects()
        let link = relay.firstLink
        let run = "disable-mid-run"
        try relay.start("Synthetic pending request", runID: run, linkID: link)
        try await waitUntil("the phone receives the started frame") {
            relay.sent[link]?.contains(.started(runId: run)) == true
        }
        XCTAssertEqual(engine.runCount, 1)
        let nativeApproval = UUID()
        engine.reply("Synthetic reply still waiting in the unsealed buffer")
        engine.approval(nativeApproval)
        try await waitUntil("the phone receives the pending approval") {
            relay.approvalID(linkID: link) != nil
        }
        let approval = try XCTUnwrap(relay.approvalID(linkID: link))
        // Receipt of the following approval proves the earlier reply event
        // reached the host. Its batching timer remains held until cancellation.
        XCTAssertFalse((relay.sent[link] ?? []).contains { body in
            if case .reply(let runID, _) = body { return runID == run }; return false
        })
        try relay.start("Synthetic suspended admission", runID: pendingRun,
                        chatID: "pending-chat", linkID: link)
        try await waitUntil("the second chat is suspended before admission completes") { pendingAdmission != nil }
        XCTAssertFalse(relay.sent[link]?.contains(.started(runId: pendingRun)) == true)

        let disabledAt = ContinuousClock.now
        host.setEnabled(false)
        XCTAssertFalse(host.isEnabled)
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertEqual(engine.stopCount, 1, "Local cancellation must not wait for relay delivery")
        // No reconnect, fixture reattachment or enable call is allowed between
        // disabling the host and receiving its terminal encrypted frame.
        try await waitUntil("the disabled host delivers its terminal frame on the existing relay") {
            relay.sent[link]?.contains(.finished(runId: run, reason: .stopped)) == true &&
                relay.sent[link]?.contains(.error(runId: pendingRun, code: .deviceOff)) == true
        }
        XCTAssertLessThan(disabledAt.duration(to: ContinuousClock.now), .seconds(5))
        let sent = relay.sent[link] ?? []
        let denial = try XCTUnwrap(sent.firstIndex(of: .approvalResult(runId: run, approvalId: approval, allow: false)))
        let terminal = try XCTUnwrap(sent.firstIndex(of: .finished(runId: run, reason: .stopped)))
        XCTAssertLessThan(denial, terminal, "Pending approvals must settle before the stopped frame")
        XCTAssertEqual(sent.filter { $0 == .finished(runId: run, reason: .stopped) }.count, 1)
        XCTAssertFalse(sent.contains { body in
            if case .reply(let runID, _) = body { return runID == run }; return false
        }, "Opting out must discard reply text that was not already sealed into the outbox")
        XCTAssertEqual(sent.filter { $0 == .error(runId: pendingRun, code: .deviceOff) }.count, 1)
        XCTAssertFalse(sent.contains(.started(runId: pendingRun)))
        XCTAssertFalse(sent.contains { body in
            if case .finished(let runID, _) = body { return runID == pendingRun }; return false
        }, "A phone that has not received started needs an admission error, not a finished event")
        XCTAssertFalse(host.isEnabled)

        // An admission that eventually returns after opt-out must dispose its
        // prepared handle without starting it or emitting another terminal.
        let resumeAdmission = pendingAdmission
        pendingAdmission = nil
        resumeAdmission?.resume()
        try await waitUntil("the late prepared handle is discarded") { pendingStops == 1 }
        XCTAssertEqual(pendingBegins, 0)
        XCTAssertEqual(relay.sent[link]?.filter { $0 == .error(runId: pendingRun, code: .deviceOff) }.count, 1)
        XCTAssertFalse(relay.sent[link]?.contains(.started(runId: pendingRun)) == true)

        try await waitUntil("disabling cancels the incoming relay listener") { !relay.isReceiving }
        try relay.start("Must not run while disabled", runID: "after-disable", linkID: link)
        await Task.yield()
        XCTAssertEqual(engine.runCount, 1)
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertFalse(relay.sent[link]?.contains(.started(runId: "after-disable")) == true)
    }

    func testQRCodeRunPolicyDecisionsTimeoutStopsRestartAndBothUnlinks() async throws {
        let phone = try ReferencePhone()
        defer { phone.close() }
        var relay = try await makeRelay(phone)
        let vault = ReferenceKeyStore()
        let engine = ReferenceRunEngine()
        let clock = ReferenceClock()
        var host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        try await attach(host, relay: relay, engine: engine)
        host.setProjectAllowed("fixture-project", allowed: true)
        try await pair(host, phone: phone)

        let projects = try await phone.send(.init(action: "list"))
        XCTAssertEqual(projects.projectIds, ["fixture-project"])
        let stale = try await phone.send(.init(action: "staleStart"))
        XCTAssertEqual(stale.event, "staleRejected")
        XCTAssertEqual(stale.code, "device_off")
        let negotiatedStale = try await phone.send(.init(action: "staleStartNegotiated"))
        XCTAssertEqual(negotiatedStale.event, "staleRejected")
        XCTAssertEqual(negotiatedStale.code, "start_expired")
        let afterStale = try await phone.send(.init(action: "list"))
        XCTAssertEqual(afterStale.projectIds, ["fixture-project"])
        let aboveCeiling = try await phone.send(.init(action: "start", projectId: "fixture-project", mode: "fullAccessV2"))
        XCTAssertEqual(aboveCeiling.code, "approval_mode_forbidden")
        let ungranted = try await phone.send(.init(action: "start", projectId: "other-project", mode: "askForApproval"))
        XCTAssertEqual(ungranted.code, "project_unavailable")
        XCTAssertEqual(engine.runCount, 0)

        let start = ReferencePhone.Command(action: "start", projectId: "fixture-project", mode: "askForApproval")
        _ = try await phone.send(start)
        let localApproval = try await triggerApproval(engine, phone: phone)
        XCTAssertTrue(host.authorizeLocalApproval(threadID: engine.threadID, approvalID: localApproval, allow: true))
        XCTAssertFalse(host.authorizeLocalApproval(threadID: engine.threadID, approvalID: localApproval, allow: false))
        engine.endApproval(localApproval, allow: true)
        _ = try await phone.send(.init(action: "decide", allow: false))
        let localResult = try await phone.send(.init(action: "approvalResult"))
        XCTAssertEqual(localResult.allow, true)
        let remoteStop = try await phone.send(.init(action: "stop"))
        XCTAssertEqual(remoteStop.reason, "stopped")
        XCTAssertEqual(engine.stopCount, 1)

        _ = try await phone.send(start)
        let remoteApproval = try await triggerApproval(engine, phone: phone)
        _ = try await phone.send(.init(action: "decide", allow: true))
        let remoteResult = try await phone.send(.init(action: "approvalResult"))
        XCTAssertEqual(remoteResult.allow, true)
        XCTAssertFalse(host.authorizeLocalApproval(threadID: engine.threadID, approvalID: remoteApproval, allow: false))
        host.stopPhoneRun(threadID: engine.threadID)
        let localStop = try await phone.send(.init(action: "finished"))
        XCTAssertEqual(localStop.reason, "stopped")
        XCTAssertEqual(engine.stopCount, 2)

        _ = try await phone.send(start)
        _ = try await triggerApproval(engine, phone: phone)
        try await waitUntil("approval clock was installed") { clock.waiting }
        clock.expireApproval()
        let timedOut = try await phone.send(.init(action: "approvalResult"))
        XCTAssertEqual(timedOut.allow, false)
        _ = try await phone.send(.init(action: "stop"))

        // The legacy peer keeps its original attachment. The XD2 peer replaces
        // the grant while retaining the same encrypted channel and storage.
        host.disconnectFixture()
        if ProcessInfo.processInfo.environment["FUSION_DEVICE_LINK_QA_REATTACH"] == "1" {
            let previous = relay.binding.sessionID
            relay = try await makeRelay(phone, command: .init(action: "reauthorizeMac"))
            XCTAssertNotEqual(relay.binding.sessionID, previous)
        }
        host = makeHost(vault, clock)
        try await attach(host, relay: relay, engine: engine)
        let next = try await phone.send(.init(action: "list"))
        XCTAssertEqual(next.projectIds, ["fixture-project"])
        let afterRestart = try await phone.send(start)
        XCTAssertEqual(afterRestart.event, "started")
        XCTAssertEqual(engine.lastContinuationThreadID, engine.threadID)
        _ = try await triggerApproval(engine, phone: phone)
        host.setEnabled(false)
        XCTAssertFalse(host.isEnabled)
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertEqual(engine.stopCount, 4)

        // Reopen with the existing counters. The encrypted terminal frames are
        // delivered from the durable outbox when the stream is available again.
        try await attach(host, relay: relay, engine: engine)
        let drained = try await phone.send(.init(action: "finished"))
        XCTAssertEqual(drained.reason, "stopped")
        XCTAssertEqual(drained.deniedPendingApproval, true)
        _ = try await phone.send(.init(action: "unlink"))
        try await waitUntil("phone unlink reaches Mac") { host.phones.isEmpty }
        try await pair(host, phone: phone)
        let id = try XCTUnwrap(host.phones.first?.id)
        host.unlink(id)
        let revoked = try await phone.send(.init(action: "observeRevoked"))
        XCTAssertEqual(revoked.event, "revoked")
        XCTAssertTrue(host.phones.isEmpty)
        let closed = try await phone.send(.init(action: "shutdown"))
        XCTAssertEqual(closed.event, "closed")
    }

    func testQueuedUnlinkRevokesOriginalLinkOnLoopbackAndAllowsAnotherPair() async throws {
        let phone = try ReferencePhone()
        defer { phone.close() }
        let relay = try await makeRelay(phone)
        let vault = ReferenceKeyStore()
        let clock = ReferenceClock()
        let engine = ReferenceRunEngine()
        var host = makeHost(vault, clock)
        defer { host.disconnectFixture() }
        try await attach(host, relay: relay, engine: engine)
        try await pair(host, phone: phone)
        let id = try XCTUnwrap(host.phones.first?.id)
        // No authorized transport: unlink must remain durable until reconnect.
        host.disconnectFixture()
        host.unlink(id)
        XCTAssertEqual(host.pendingUnlinkCount, 1)
        XCTAssertTrue(host.phones.isEmpty)
        host = makeHost(vault, clock)
        try await attach(host, relay: relay, engine: engine)
        let revoked = try await phone.send(.init(action: "observeRevoked"))
        XCTAssertEqual(revoked.event, "revoked")
        try await waitUntil("queued unlink acknowledged after relaunch") { host.pendingUnlinkCount == 0 }
        XCTAssertTrue(host.phones.isEmpty)
        try await pair(host, phone: phone)
        let replacement = try XCTUnwrap(host.phones.first?.id)
        XCTAssertNotEqual(replacement, id)
        let links = try await relay.links()
        XCTAssertEqual(links.map(\.linkID), [replacement])
        let closed = try await phone.send(.init(action: "shutdown"))
        XCTAssertEqual(closed.event, "closed")
    }

    func testTypedPairingMatchesReferenceWords() async throws {
        let phone = try ReferencePhone()
        defer { phone.close() }
        let relay = try await makeRelay(phone)
        let host = makeHost(ReferenceKeyStore(), ReferenceClock())
        defer { host.disconnectFixture() }
        try await attach(host, relay: relay, engine: ReferenceRunEngine())
        host.beginPairing()
        try await waitUntil("typed offer") {
            if case .offer = host.pairingState { return true }
            return false
        }
        let offer = try XCTUnwrap(host.pairing)
        let code = try XCTUnwrap(offer.code)
        let comparison = try await phone.send(.init(action: "typedBegin", offerId: offer.id, code: code))
        try await waitUntil("typed comparison words") {
            if case .comparing(let offer) = host.pairingState { return offer.words.count == 4 }
            return false
        }
        // Do not put issued words in XCTest failure output.
        XCTAssertTrue(comparison.words == host.pairing?.words)
        host.confirmWords(true)
        XCTAssertTrue(host.pairingState == .waitingForPhone)
        let paired = try await phone.send(.init(action: "typedConfirm", match: true))
        XCTAssertEqual(paired.event, "paired")
        try await waitUntil("typed link is confirmed") {
            host.pairingState == .linked && host.phones.count == 1
        }
        _ = try await phone.send(.init(action: "shutdown"))
    }

    func testWrongCodesRetireOffersAndFifthLocksOverReferenceRelay() async throws {
        let phone = try ReferencePhone()
        defer { phone.close() }
        let relay = try await makeRelay(phone)
        let host = makeHost(ReferenceKeyStore(), ReferenceClock())
        defer { host.disconnectFixture() }
        try await attach(host, relay: relay, engine: ReferenceRunEngine())
        host.beginPairing()
        var previous: String?
        for _ in 0..<5 {
            try await waitUntil("fresh offer after failure") {
                host.pairing?.code != nil && host.pairing?.id != previous
            }
            let offer = try XCTUnwrap(host.pairing)
            let code = try XCTUnwrap(offer.code)
            let wrongCode = (code.first == "0" ? "1" : "0") + String(code.dropFirst())
            let typed = try await phone.send(.init(action: "typedBegin", offerId: offer.id, code: wrongCode))
            XCTAssertEqual(typed.event, "typedWords")
            try await waitUntil("Mac displays comparison") { host.pairing?.words.count == 4 }
            host.confirmWords(true)
            let rejected = try await phone.send(.init(action: "typedWrongCode"))
            XCTAssertEqual(rejected.event, "typedRejected")
            previous = offer.id
        }
        try await waitUntil("fifth failure locks pairing") { host.pairingState == .failed(.locked) }
        XCTAssertTrue(host.phones.isEmpty)
        XCTAssertNil(host.pairing?.qrPayload)
        try await pair(host, phone: phone)
        _ = try await phone.send(.init(action: "shutdown"))
    }

    func testSimultaneousChatsKeepRepliesApprovalsAndStopsWithinTheirLinkAndChat() async throws {
        let relay = try ReferenceRunRelay()
        let vault = ReferenceKeyStore()
        try relay.seed(vault)
        let host = makeHost(vault, ReferenceClock())
        defer { host.disconnectFixture() }
        var threads: [String: UUID] = [:]
        var streams: [String: AsyncStream<NativePhoneRunEvent>.Continuation] = [:]
        var stopped: Set<String> = []
        var decisions: [String: Bool] = [:]
        try host.useFixture(relay: relay, projects: {
            [.init(id: "primary", name: "Primary", isAllowed: true),
             .init(id: "secondary", name: "Secondary", isAllowed: true)]
        }, start: { request, isCurrent in
            let prompt = request.prompt
            if prompt == "not-ready" {
                throw NativePhoneRunAdmissionError(.deviceOff, localNotice: "Connect the selected model on this Mac.")
            }
            let (stream, continuation) = AsyncStream.makeStream(of: NativePhoneRunEvent.self)
            let legacy = request.projectID == "primary" ? request.legacyThreadID : nil
            let threadID = request.threadID ?? legacy ?? UUID()
            return .init(threadID: threadID, events: stream, decide: { id, allow in
                decisions[prompt] = allow
                continuation.yield(.approvalEnded(id, allow))
            }, stop: {
                stopped.insert(prompt)
                continuation.finish()
            }, begin: {
                guard isCurrent() else { throw NativePhoneRunAdmissionError(.runBusy) }
                threads[prompt] = threadID
                streams[prompt] = continuation
            })
        })
        await host.refreshProjects()
        let first = relay.firstLink
        let second = relay.secondLink
        try relay.start("first", runID: "same-run", linkID: first)
        try relay.start("second", runID: "same-run", linkID: second)
        try relay.start("third", runID: "other-project", projectID: "secondary", linkID: first)
        try relay.start("fourth", runID: "other-chat", chatID: "other-chat", linkID: first)
        try await waitUntil("four unrelated runs are visible") { host.visibleRuns.count == 4 }
        XCTAssertEqual(threads["first"], relay.legacyThreadID)
        XCTAssertEqual(Set(threads.values).count, 4)

        try relay.start("busy", runID: "occupied", linkID: first)
        try await waitUntil("an overlapping chat is rejected") {
            relay.sent[first]?.contains(.error(runId: "occupied", code: .runBusy)) == true
        }
        XCTAssertNil(threads["busy"])
        try relay.start("not-ready", runID: "not-ready", chatID: "unavailable-chat", linkID: first)
        try await waitUntil("the unavailable model produces a generic phone error and a Mac notice") {
            relay.sent[first]?.contains(.error(runId: "not-ready", code: .deviceOff)) == true
        }
        XCTAssertEqual(host.runAdmissionNotice, "Connect the selected model on this Mac.")
        XCTAssertNil(threads["not-ready"])

        let nativeApproval = UUID()
        streams["first"]?.yield(.reply("only first"))
        streams["second"]?.yield(.reply("only second"))
        streams["first"]?.yield(.approval(nativeApproval, "First review"))
        streams["second"]?.yield(.approval(nativeApproval, "Second review"))
        try await waitUntil("both phones receive separate approvals") {
            relay.approvalID(linkID: first) != nil && relay.approvalID(linkID: second) != nil
        }
        let firstApproval = try XCTUnwrap(relay.approvalID(linkID: first))
        let secondApproval = try XCTUnwrap(relay.approvalID(linkID: second))
        XCTAssertNotEqual(firstApproval, secondApproval)
        try relay.sendPhone(.decision(runId: "same-run", approvalId: firstApproval, allow: false), linkID: second)
        await relay.waitForDelivery()
        XCTAssertTrue(decisions.isEmpty)

        let firstThread = try XCTUnwrap(threads["first"])
        XCTAssertTrue(host.authorizeLocalApproval(threadID: firstThread, approvalID: nativeApproval, allow: true))
        streams["first"]?.yield(.approvalEnded(nativeApproval, true))
        try relay.sendPhone(.decision(runId: "same-run", approvalId: secondApproval, allow: false), linkID: second)
        try await waitUntil("the respective approval outcomes are returned") {
            relay.sent[first]?.contains(.approvalResult(runId: "same-run", approvalId: firstApproval, allow: true)) == true &&
                relay.sent[second]?.contains(.approvalResult(runId: "same-run", approvalId: secondApproval, allow: false)) == true
        }
        XCTAssertEqual(decisions, ["second": false])

        try relay.sendPhone(.stop(runId: "same-run"), linkID: first)
        try await waitUntil("first run stops and both replies remain separate") {
            relay.sent[first]?.contains(.finished(runId: "same-run", reason: .stopped)) == true &&
                relay.sent[second]?.contains(.reply(runId: "same-run", text: "only second")) == true
        }
        XCTAssertTrue(relay.sent[first]?.contains(.reply(runId: "same-run", text: "only first")) == true)
        XCTAssertFalse(relay.sent[second]?.contains(.finished(runId: "same-run", reason: .stopped)) == true)
        XCTAssertEqual(stopped, ["first"])

        try relay.start("continued", runID: "follow-up", linkID: first)
        try await waitUntil("the stopped chat can be continued") { threads["continued"] != nil }
        XCTAssertEqual(threads["continued"], firstThread)
        host.setProjectAllowed("primary", allowed: false)
        XCTAssertEqual(stopped, ["first", "second", "fourth", "continued"])
        XCTAssertEqual(host.visibleRuns.map(\.threadID), [try XCTUnwrap(threads["third"])])
        host.setEnabled(false)
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertEqual(stopped, ["first", "second", "third", "fourth", "continued"])
    }

    private func makeRelay(_ phone: ReferencePhone, command: ReferencePhone.Command? = nil) async throws -> NativeDeviceLinkRelay {
        let ready = try await phone.send(command)
        XCTAssertEqual(ready.event, "ready")
        XCTAssertEqual(ready.origin, "http://127.0.0.1:3410")
        let issuer = try NativeIssuer(try XCTUnwrap(ready.issuer))
        let owner = try NativeAccount(ownerId: try XCTUnwrap(ready.ownerId), displayName: "Fixture", email: "fixture@example.test")
        let sessionID = try XCTUnwrap(ready.sessionId.flatMap(UUID.init(uuidString:)))
        let date = ISO8601DateFormatter()
        date.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expiry = try XCTUnwrap(ready.expiresAt.flatMap { date.date(from: $0) })
        let session = try NativeSession(issuer: issuer, sessionId: sessionID, account: owner, expiresAt: expiry,
                                        capabilities: NativeCapability.allCases, consentScopes: [.deviceLink])
        let relay = try NativeDeviceLinkRelay(fixtureGrant: .init(session: session,
            accessToken: NativeAccessToken(try XCTUnwrap(ready.accessToken))))
        XCTAssertTrue(ready.accountBinding == relay.binding.accountBinding)
        return relay
    }

    private func makeHost(_ vault: ReferenceKeyStore, _ clock: ReferenceClock) -> NativeDeviceLinkHost {
        NativeDeviceLinkHost(storage: vault, now: { clock.now }, sleep: { try await clock.sleep($0) })
    }

    private func persistedThreadKeys(_ vault: ReferenceKeyStore, linkID: String) throws -> Set<String> {
        let data = try XCTUnwrap(vault.load())
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let links = try XCTUnwrap(state["links"] as? [String: Any])
        let link = try XCTUnwrap(links[linkID] as? [String: Any])
        let threads = try XCTUnwrap(link["threads"] as? [String: String])
        return Set(threads.keys)
    }

    private func attach(_ host: NativeDeviceLinkHost, relay: NativeDeviceLinkRelay, engine: ReferenceRunEngine) async throws {
        try host.useFixture(relay: relay, projects: {
            [.init(id: "fixture-project", name: "Trail Distance", isAllowed: false),
             .init(id: "other-project", name: "Other Project", isAllowed: false)]
        }, start: { try engine.begin($0, isCurrent: $1) })
        await host.refreshProjects()
    }

    private func pair(_ host: NativeDeviceLinkHost, phone: ReferencePhone) async throws {
        host.beginPairing()
        try await waitUntil("QR offer") { host.pairing?.qrPayload != nil }
        let qr = try XCTUnwrap(host.pairing?.qrPayload)
        let result = try await phone.send(.init(action: "pair", qr: qr))
        XCTAssertEqual(result.event, "paired")
        try await waitUntil("link is confirmed") { host.phones.count == 1 }
    }

    private func triggerApproval(_ engine: ReferenceRunEngine, phone: ReferencePhone) async throws -> UUID {
        let id = UUID()
        engine.approval(id)
        let approval = try await phone.send(.init(action: "approval"))
        XCTAssertNotNil(approval.approvalId.flatMap(UUID.init(uuidString:)))
        XCTAssertNotEqual(approval.approvalId, id.uuidString.lowercased())
        return id
    }

    private func waitUntil(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<400 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(description)")
        throw ReferencePhone.Failure.invalidResponse
    }
}

@MainActor
private final class ReferenceRunEngine {
    let threadID = UUID()
    private(set) var lastContinuationThreadID: UUID?
    private(set) var runCount = 0
    private(set) var stopCount = 0
    private var events: AsyncStream<NativePhoneRunEvent>.Continuation?

    func begin(_ request: NativePhoneRunRequest, isCurrent: @escaping @MainActor () -> Bool) throws -> NativePhoneRunHandle {
        let (stream, continuation) = AsyncStream.makeStream(of: NativePhoneRunEvent.self)
        return .init(threadID: threadID, events: stream, decide: { [weak self] id, allow in
            self?.endApproval(id, allow: allow)
        }, stop: { [weak self] in
            self?.stopCount += 1
            self?.events = nil
            continuation.finish()
        }, begin: { [weak self] in
            guard isCurrent(), let self else { throw NativePhoneRunAdmissionError(.runBusy) }
            self.events = continuation
            self.lastContinuationThreadID = request.threadID
            self.runCount += 1
        })
    }

    func reply(_ text: String) { events?.yield(.reply(text)) }
    func approval(_ id: UUID) { events?.yield(.approval(id, "Fixture review")) }
    func endApproval(_ id: UUID, allow: Bool) { events?.yield(.approvalEnded(id, allow)) }
}

@MainActor
private final class ReferenceClock {
    private var generation = 0
    private var waitingCount = 0
    var holdReplyFlushes = false
    var holdReceiveReplay = false
    private(set) var waitingForReceiveReplay = false
    var fixedNow: Int64?
    var now: Int64 { fixedNow ?? Int64(Date().timeIntervalSince1970 * 1_000) }
    var waiting: Bool { waitingCount > 0 }

    func sleep(_ duration: Duration) async throws {
        if duration == .seconds(30), holdReceiveReplay {
            waitingForReceiveReplay = true
            defer { waitingForReceiveReplay = false }
            while holdReceiveReplay { try await Task.sleep(for: .milliseconds(15)) }
            return
        }
        if duration == .milliseconds(1600) {
            while holdReplyFlushes { try await Task.sleep(for: .milliseconds(15)) }
        }
        guard duration > .seconds(590), duration <= .seconds(600) else {
            return try await Task.sleep(for: duration)
        }
        let current = generation
        waitingCount += 1
        defer { waitingCount -= 1 }
        while generation == current { try await Task.sleep(for: .milliseconds(15)) }
    }

    func expireApproval() { generation += 1 }
}

private final class ReferenceKeyStore: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?

    func load() throws -> Data? { lock.withLock { bytes } }
    func save(_ data: Data) throws { lock.withLock { bytes = data } }
    func delete() throws { lock.withLock { bytes = nil } }
}

@MainActor
private final class ReferenceRunRelay: NativeDeviceLinkRelaying {
    private struct SavedLink: Encodable {
        let material: NativeDeviceLinkMaterial
        let session: UUID
        let date = Date()
        let name: String
        let confirmed = true
        let proofSent = false
        let sendCounter: UInt64 = 1
        let receiveCounter: UInt64 = 1
        let receivedDigests: [Data] = []
        let outbox: [String] = []
        let admittedRuns: Set<String> = []
        let threads: [String: UUID]
    }

    private struct SavedState: Encodable {
        let identity = NativeDeviceLinkPairing.newIdentity()
        let enabled = true
        let ceiling = NativeDeviceLinkMode.askForApproval
        let projects = ["primary", "secondary"]
        let links: [String: SavedLink]
        let revocations: [String] = []
        let approvals: [String] = []
    }

    enum AttachmentBehavior { case unsupported, available }

    nonisolated let binding: NativeDeviceLinkBinding
    var attachmentBehavior = AttachmentBehavior.unsupported
    var hideInventory = false
    var fixtureClock: ReferenceClock?
    var holdPhoneFrames = false
    var retainPhoneDeliveries = false
    private var retainedPhoneDeliveries: [(String, NativeDeviceLinkEvent)] = []
    var retainedPhoneIDs: Set<String> { Set(retainedPhoneDeliveries.map(\.0)) }
    private var heldPhoneFrames: [(frame: String, linkID: String, acceptedAt: Int64)] = []
    private var expectedSigningKey: Data?
    private(set) var lastSigningKey: Data?
    private(set) var attachmentAttempts = 0
    var failNextAttachment = false
    private(set) var streamOpenings = 0
    /// Openings whose `.ready` the host has handled and whose rows are now being read.
    private(set) var streamsReading = 0
    private(set) var deliveredFrames = 0
    let firstLink = NativeDeviceLinkCrypto.base64url(Data(repeating: 1, count: 24))
    let secondLink = NativeDeviceLinkCrypto.base64url(Data(repeating: 2, count: 24))
    let legacyThreadID = UUID()
    private var input = AsyncStream.makeStream(of: NativeDeviceLinkEvent.self)
    private var linksByID: [String: SavedLink] = [:]
    private var phoneCounter: [String: UInt64] = [:]
    private var macCounter: [String: UInt64] = [:]
    private var lastDelivery: String?
    private var acknowledgements: Set<String> = []
    private(set) var sent: [String: [NativeDeviceLinkBody]] = [:]
    private(set) var isReceiving = false

    private var now: Int64 { fixtureClock?.now ?? Int64(Date().timeIntervalSince1970 * 1_000) }

    init() throws {
        let issuer = try NativeIssuer("https://fixture.example.test")
        binding = .init(issuer: issuer, sessionID: UUID(),
            accountBinding: NativeDeviceLinkCrypto.accountBinding(issuer: issuer.description, ownerID: "fixture-owner"))
        for (index, linkID) in [firstLink, secondLink].enumerated() {
            let firstByte = UInt8(index * 4 + 1)
            let material = NativeDeviceLinkMaterial(origin: issuer.description,
                accountBinding: binding.accountBinding, linkId: linkID,
                localPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: firstByte, count: 32)),
                peerPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: firstByte + 1, count: 32)),
                sendKey: Data(repeating: firstByte + 2, count: 32),
                receiveKey: Data(repeating: firstByte + 3, count: 32))
            linksByID[linkID] = .init(material: material, session: binding.sessionID,
                name: "Phone \(index + 1)", threads: index == 0 ? ["chat": legacyThreadID] : [:])
        }
    }

    init(replacing original: ReferenceRunRelay, sessionID: UUID = UUID()) {
        binding = .init(issuer: original.binding.issuer, sessionID: sessionID,
                        accountBinding: original.binding.accountBinding)
        linksByID = original.linksByID
        phoneCounter = original.phoneCounter
        macCounter = original.macCounter
        expectedSigningKey = original.lastSigningKey
    }

    func seed(_ storage: ReferenceKeyStore) throws {
        try storage.save(JSONEncoder().encode(SavedState(links: linksByID)))
    }

    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        isReceiving = true
        streamOpenings += 1
        defer { isReceiving = false }
        try await event(.ready)
        streamsReading += 1
        for await frame in input.stream {
            try await event(frame)
            deliveredFrames += 1
        }
    }

    func offer() async throws -> NativeDeviceLinkOffer { throw ReferencePhone.Failure.invalidResponse }
    func links() async throws -> [NativeDeviceLinkRelayLink] {
        if hideInventory { return [] }
        return linksByID.map { .init(linkID: $0.key, createdAt: $0.value.date) }
    }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {
        attachmentAttempts += 1
        if failNextAttachment {
            failNextAttachment = false
            throw NativeDeviceLinkRelayError.http(status: 503, code: .backendUnavailable)
        }
        guard attachmentBehavior == .available else {
            throw NativeDeviceLinkRelayError.http(status: 400, code: .invalidLink)
        }
        let publicKey = identity.publicKey.rawRepresentation
        guard expectedSigningKey == nil || expectedSigningKey == publicKey, linksByID[linkID] != nil else {
            throw NativeDeviceLinkRelayError.http(status: 403, code: .accessDenied)
        }
        lastSigningKey = publicKey
    }
    func revokeFromStream(_ id: String) {
        linksByID[id] = nil
        input.continuation.yield(.revoked(id: UUID().uuidString.lowercased(), linkID: id))
    }
    func confirm(linkID: String) async throws -> Bool { false }
    func acknowledge(id: String) async throws {
        acknowledgements.insert(id)
        retainedPhoneDeliveries.removeAll { $0.0 == id }
    }
    func revoke(linkID: String) async throws { linksByID[linkID] = nil }

    func send(linkID: String, frame: String) async throws {
        let sequence = macCounter[linkID, default: 1]
        let body = try NativeDeviceLinkEnvelope.open(frame, expectedCounter: sequence, now: now,
                                                    material: peerMaterial(linkID))
        macCounter[linkID] = sequence + 1
        if case .message(let message) = body { sent[linkID, default: []].append(message) }
    }

    func start(_ prompt: String, runID: String, projectID: String = "primary", chatID: String = "chat",
               linkID: String) throws {
        try sendPhone(.start(runId: runID, chatId: chatID, projectId: projectID,
                             mode: .askForApproval, prompt: prompt), linkID: linkID)
    }

    @discardableResult
    func sendPhone(_ body: NativeDeviceLinkBody, linkID: String, timestamp: Int64? = nil) throws -> String {
        let sequence = phoneCounter[linkID, default: 1]
        let frame = try NativeDeviceLinkEnvelope.seal(body, counter: sequence, timestamp: timestamp ?? now,
                                                    material: peerMaterial(linkID))
        phoneCounter[linkID] = sequence + 1
        if holdPhoneFrames {
            heldPhoneFrames.append((frame, linkID, now))
        } else {
            deliverPhoneFrame(frame, linkID: linkID)
        }
        return frame
    }

    /// Models the old broker's retention policy; it never changes either peer's counter.
    func expireHeldPhoneFrames() -> Int {
        let before = heldPhoneFrames.count
        heldPhoneFrames.removeAll { now - $0.acceptedAt > 600_000 }
        return before - heldPhoneFrames.count
    }

    @discardableResult
    func deliverPhoneFrame(_ frame: String, linkID: String) -> String {
        let id = UUID().uuidString
        lastDelivery = id
        let event = NativeDeviceLinkEvent.frame(id: id, linkID: linkID, frame: frame)
        if retainPhoneDeliveries { retainedPhoneDeliveries.append((id, event)) }
        input.continuation.yield(event)
        return id
    }

    func redeliverRetainedPhoneFrames() {
        for (_, event) in retainedPhoneDeliveries { input.continuation.yield(event) }
    }

    /// rc.6 sends every unacknowledged row again, in order, when a stream reopens.
    func reconnectRetainingPhoneFrames() {
        let previous = input
        input = AsyncStream.makeStream(of: NativeDeviceLinkEvent.self)
        redeliverRetainedPhoneFrames()
        previous.continuation.finish()
    }

    func waitForDelivery() async {
        guard let id = lastDelivery else { return }
        for _ in 0..<100 {
            if acknowledgements.contains(id) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The encrypted frame was not acknowledged")
    }

    func approvalID(linkID: String) -> String? {
        sent[linkID]?.compactMap { event in
            if case .approval(_, let id, _, _) = event { return id }
            return nil
        }.first
    }

    private func peerMaterial(_ linkID: String) throws -> NativeDeviceLinkMaterial {
        guard let material = linksByID[linkID]?.material else { throw ReferencePhone.Failure.invalidResponse }
        return .init(origin: material.origin, accountBinding: material.accountBinding, linkId: material.linkId,
            localPublicKey: material.peerPublicKey, peerPublicKey: material.localPublicKey,
            sendKey: material.receiveKey, receiveKey: material.sendKey)
    }
}

private final class ReferencePhone: @unchecked Sendable {
    enum Failure: Error { case invalidResponse }
    struct Command: Encodable, Sendable {
        let action: String
        var qr: String?
        var projectId: String?
        var mode: String?
        var allow: Bool?
        var offerId: String?
        var code: String?
        var match: Bool?
    }
    struct Response: Decodable, Sendable {
        let ok: Bool
        var event: String?
        var origin: String?
        var issuer: String?
        var ownerId: String?
        var sessionId: String?
        var accessToken: String?
        var expiresAt: String?
        var accountBinding: String?
        var projectIds: [String]?
        var code: String?
        var runId: String?
        var approvalId: String?
        var allow: Bool?
        var reason: String?
        var deniedPendingApproval: Bool?
        var words: [String]?
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let io = DispatchQueue(label: "FusionDeviceLinkReferencePhone")

    init() throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["FUSION_DEVICE_LINK_QA_DIR"], let home = env["QA_EXPECTED_HOME"],
              home == NSHomeDirectory(), home.hasPrefix(directory + "/") else {
            throw XCTSkip("The pinned loopback phone requires the isolated 78J checkpoint.")
        }
        let executable = URL(fileURLWithPath: directory).appendingPathComponent("web-peer/run-swift-peer")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw XCTSkip("The pinned TypeScript peer fixture is unavailable.")
        }
        process.executableURL = executable
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func send(_ command: Command?) async throws -> Response {
        try await withCheckedThrowingContinuation { continuation in
            io.async {
                do {
                    if let command {
                        var bytes = try JSONEncoder().encode(command)
                        bytes.append(10)
                        try self.input.fileHandleForWriting.write(contentsOf: bytes)
                    }
                    var line = Data()
                    while line.count < 8192 {
                        guard let fragment = try self.output.fileHandleForReading.read(upToCount: 1),
                              let byte = fragment.first else { throw Failure.invalidResponse }
                        if byte == 10 {
                            let response = try JSONDecoder().decode(Response.self, from: line)
                            guard response.ok else { throw Failure.invalidResponse }
                            continuation.resume(returning: response)
                            return
                        }
                        line.append(byte)
                    }
                    throw Failure.invalidResponse
                } catch { continuation.resume(throwing: Failure.invalidResponse) }
            }
        }
    }

    func close() {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
    }
}
#endif
