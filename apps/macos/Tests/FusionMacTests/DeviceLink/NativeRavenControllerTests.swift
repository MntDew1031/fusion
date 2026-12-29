import AppKit
import CryptoKit
import Foundation
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeRavenControllerTests: XCTestCase {
    private static let testOrigin = "https://fusion-raven-test.example.test"

    private func makeBinding(sessionID: UUID = UUID()) throws -> NativeDeviceLinkBinding {
        let issuer = try NativeIssuer(Self.testOrigin)
        let digest = Data(SHA256.hash(data: Data("raven-test-owner".utf8)))
        let accountBinding = "fdla1_" + NativeDeviceLinkCrypto.base64url(digest)
        return NativeDeviceLinkBinding(issuer: issuer, sessionID: sessionID, accountBinding: accountBinding)
    }

    private func makeOfferID() -> String {
        NativeDeviceLinkCrypto.base64url(Data((0..<24).map { _ in UInt8.random(in: 0...255) }))
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "fusion.test.raven.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2.0,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() >= deadline {
                XCTFail("Timed out waiting for: \(description)", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - 1. Pairing: QR happy path

    func testQRPairingHappyPath() async throws {
        let binding = try makeBinding()
        let offerID = makeOfferID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let expiresAt = now.addingTimeInterval(180)
        let ravenIdentity = Curve25519.KeyAgreement.PrivateKey()
        let ravenPairing = try NativeDeviceLinkPairing(identity: ravenIdentity.rawRepresentation)
        let display = try ravenPairing.begin(
            origin: Self.testOrigin, accountBinding: binding.accountBinding,
            offerId: offerID, expiresAt: Int64(expiresAt.timeIntervalSince1970 * 1_000),
            now: Int64(now.timeIntervalSince1970 * 1_000)
        )

        let relay = MockRavenRelay(binding: binding)
        relay.confirmReturnsLinked = true
        relay.offerToClaim = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expiresAt)

        let storage = InMemoryStorage()
        let defaults = makeDefaults()
        let controller = NativeRavenController(storage: storage, defaults: defaults, now: { now }, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        controller.ravenVisibilityEnabled = true
        controller.attachRelayForTesting(relay)
        relay.emit(.ready)
        try await waitUntil("connected") { controller.isConnected }

        controller.submitQRText(display.qrPayload)
        try await waitUntil("qr-phone-proof sent") { relay.sentFrames.count == 1 }
        let step = try ravenPairing.receive(relay.sentFrames[0].frame, offerId: offerID, now: Int64(now.timeIntervalSince1970 * 1_000))
        guard case .completed(let deviceProof, let ravenMaterial) = step else {
            return XCTFail("Expected completed QR step, got \(step)")
        }

        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: deviceProof))
        try await waitUntil("controller linked") { controller.pairingState == .linked && controller.isLinked }
        try await waitUntil("attached as phone role") { relay.attached.contains { $0.linkID == offerID && $0.role == "phone" } }

        XCTAssertTrue(controller.showRaven)
        XCTAssertTrue(controller.shouldShowInSidebar(advertisesRavenCapability: true))
        XCTAssertFalse(controller.shouldShowInSidebar(advertisesRavenCapability: false))

        // Verify keys match symmetrically by opening the initial listProjects probe on Raven.
        try await waitUntil("listProjects sent") { relay.sentFrames.count == 2 }
        let opened = try NativeDeviceLinkEnvelope.open(
            relay.sentFrames[1].frame, expectedCounter: 1,
            now: Int64(now.timeIntervalSince1970 * 1_000), material: ravenMaterial
        )
        if case .message(.listProjects(let reqID)) = opened {
            XCTAssertTrue(NativeDeviceLinkWire.isModelDiscoveryRequest(reqID))
        } else {
            XCTFail("Expected listProjects, got \(opened)")
        }
    }

    // MARK: - 2. Pairing: Typed both approval orders

    func testTypedPairingMacApprovesFirstThenLinkedEvent() async throws {
        try await runTypedPairing(macApprovesFirst: true)
    }

    func testTypedPairingRavenApprovesFirst() async throws {
        try await runTypedPairing(macApprovesFirst: false)
    }

    private func runTypedPairing(macApprovesFirst: Bool) async throws {
        let binding = try makeBinding()
        let offerID = makeOfferID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        let expiresAt = now.addingTimeInterval(180)
        let ravenPairing = try NativeDeviceLinkPairing(identity: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        let display = try ravenPairing.begin(
            origin: Self.testOrigin, accountBinding: binding.accountBinding,
            offerId: offerID, expiresAt: Int64(expiresAt.timeIntervalSince1970 * 1_000), now: nowMS
        )

        let relay = MockRavenRelay(binding: binding)
        relay.confirmReturnsLinked = !macApprovesFirst
        let offer = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expiresAt)
        relay.availableOffers = [offer]
        relay.offerToClaim = offer

        let controller = NativeRavenController(storage: InMemoryStorage(), defaults: makeDefaults(), now: { now }, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        controller.ravenVisibilityEnabled = true
        controller.attachRelayForTesting(relay)
        relay.emit(.ready)
        try await waitUntil("connected") { controller.isConnected }

        controller.submitCode(display.code)
        try await waitUntil("typed-commit sent") { relay.sentFrames.count == 1 }
        guard case .send(let frozenKey) = try ravenPairing.receive(relay.sentFrames[0].frame, offerId: offerID, now: nowMS) else {
            return XCTFail("Expected typed-frozen-key")
        }
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: frozenKey))

        try await waitUntil("typed-reveal sent") { relay.sentFrames.count == 2 }
        guard case .words(let ravenWords) = try ravenPairing.receive(relay.sentFrames[1].frame, offerId: offerID, now: nowMS) else {
            return XCTFail("Expected comparison words")
        }
        try await waitUntil("controller comparing") {
            if case .comparing(let words, _, _) = controller.pairingState {
                return words == ravenWords && words.count == 4
            }
            return false
        }

        let deviceProof: String
        if macApprovesFirst {
            controller.confirmWords(matches: true)
            try await waitUntil("typed-phone-approval sent") { relay.sentFrames.count == 3 }
            if case .waitingForRaven = controller.pairingState {} else {
                XCTFail("Expected waitingForRaven after Mac approves first, got \(controller.pairingState)")
            }
            guard case .waiting = try ravenPairing.receive(relay.sentFrames[2].frame, offerId: offerID, now: nowMS) else {
                return XCTFail("Expected waiting on Raven before local approval")
            }
            guard case .completed(let frame, _) = try ravenPairing.approveWords(now: nowMS) else {
                return XCTFail("Expected completed after Raven approves")
            }
            deviceProof = frame
        } else {
            guard case .waiting = try ravenPairing.approveWords(now: nowMS) else {
                return XCTFail("Expected waiting on Raven before Mac approval")
            }
            controller.confirmWords(matches: true)
            try await waitUntil("typed-phone-approval sent") { relay.sentFrames.count == 3 }
            guard case .completed(let frame, _) = try ravenPairing.receive(relay.sentFrames[2].frame, offerId: offerID, now: nowMS) else {
                return XCTFail("Expected completed when Mac approves second")
            }
            deviceProof = frame
        }

        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: deviceProof))
        try await waitUntil("confirm called") { relay.confirmed.contains(offerID) }

        if macApprovesFirst {
            // Confirm returned pending; verify .linked SSE event finishes linking.
            XCTAssertFalse(controller.isLinked)
            relay.emit(.linked(id: UUID().uuidString.lowercased(), linkID: offerID))
        }
        try await waitUntil("linked") { controller.pairingState == .linked && controller.isLinked }
    }

    // MARK: - 3. Words mismatch, expiry, invalid input, startAgain (78T invariant)

    func testPairingExpiryAndStartAgainNeverShowsSpinnerWithError() async throws {
        let binding = try makeBinding()
        let offerID = makeOfferID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let relay = MockRavenRelay(binding: binding)
        let offer = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: now.addingTimeInterval(1))
        relay.availableOffers = [offer]
        relay.offerToClaim = offer

        let controller = NativeRavenController(
            storage: InMemoryStorage(),
            defaults: makeDefaults(),
            now: { now },
            sleep: { _ in try await Task.sleep(for: .milliseconds(30)) }
        )
        controller.ravenVisibilityEnabled = true
        controller.attachRelayForTesting(relay)

        // Invalid QR rejected without claiming.
        controller.submitQRText("not-json")
        XCTAssertEqual(controller.pairingState, .failed(.invalidQR))
        XCTAssertFalse(controller.pairingState.isWorking && controller.pairingState.hasError)
        XCTAssertTrue(relay.claimed.isEmpty)

        // Wrong origin QR rejected.
        controller.submitQRText("{\"version\":1,\"mode\":\"qr\",\"origin\":\"https://evil.example\",\"offerId\":\"\(offerID)\",\"devicePublicKey\":\"\(offerID)\",\"secret\":\"AAAAAAAAAAAAAAAAAAAAAA\"}")
        XCTAssertEqual(controller.pairingState, .failed(.invalidQR))

        // Invalid code rejected without claiming.
        controller.submitCode("12")
        XCTAssertEqual(controller.pairingState, .failed(.invalidCode))

        // Start again resets to entering.
        controller.startAgain()
        try await waitUntil("entering after startAgain") {
            if case .entering(let offers, false) = controller.pairingState { return offers.count == 1 }
            return false
        }
        XCTAssertFalse(controller.pairingState.hasError)

        // Valid code times out waiting for words -> failed(.expired).
        controller.submitCode("ABC234")
        try await waitUntil("expired") { controller.pairingState == .failed(.expired) }
        XCTAssertFalse(controller.pairingState.isWorking && controller.pairingState.hasError)
    }

    func testTypedPairingWordsMismatchFailsAndStartsAgain() async throws {
        let binding = try makeBinding()
        let offerID = makeOfferID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        let expiresAt = now.addingTimeInterval(180)
        let ravenPairing = try NativeDeviceLinkPairing(identity: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        let display = try ravenPairing.begin(
            origin: Self.testOrigin, accountBinding: binding.accountBinding,
            offerId: offerID, expiresAt: Int64(expiresAt.timeIntervalSince1970 * 1_000), now: nowMS
        )
        let relay = MockRavenRelay(binding: binding)
        let offer = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expiresAt)
        relay.availableOffers = [offer]
        relay.offerToClaim = offer

        let controller = NativeRavenController(storage: InMemoryStorage(), defaults: makeDefaults(), now: { now }, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        controller.ravenVisibilityEnabled = true
        controller.attachRelayForTesting(relay)
        relay.emit(.ready)
        try await waitUntil("connected") { controller.isConnected }
        controller.submitCode(display.code)
        try await waitUntil("commit sent") { relay.sentFrames.count == 1 }
        guard case .send(let frozen) = try ravenPairing.receive(relay.sentFrames[0].frame, offerId: offerID, now: nowMS) else {
            return XCTFail("Expected frozen key")
        }
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: frozen))
        try await waitUntil("reveal sent") { relay.sentFrames.count == 2 }
        _ = try ravenPairing.receive(relay.sentFrames[1].frame, offerId: offerID, now: nowMS)
        try await waitUntil("comparing") {
            if case .comparing = controller.pairingState { return true }
            return false
        }
        controller.confirmWords(matches: false)
        try await waitUntil("wordsMismatch") { controller.pairingState == .failed(.wordsMismatch) }
        XCTAssertFalse(controller.pairingState.isWorking)
        XCTAssertTrue(controller.pairingState.hasError)
        XCTAssertThrowsError(try ravenPairing.receive(relay.sentFrames[2].frame, offerId: offerID, now: nowMS))
        controller.startAgain()
        try await waitUntil("back to entering") {
            if case .entering(_, false) = controller.pairingState { return true }
            return false
        }
    }

    // MARK: - 4. Chat, streaming, models-v1, approvals, start_expired, late error

    func testChatModelsApprovalsStartExpiredAndLateErrorGuard() async throws {
        let (controller, relay, ravenMaterial, now) = try await makeLinkedController()
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        var ravenSendCounter: UInt64 = 1
        var ravenRecvCounter: UInt64 = 1

        func deliverFromRaven(_ body: NativeDeviceLinkBody) throws {
            let frame = try NativeDeviceLinkEnvelope.seal(body, counter: ravenSendCounter, timestamp: nowMS, material: ravenMaterial)
            ravenSendCounter += 1
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: ravenMaterial.linkId, frame: frame))
        }

        func nextFromMac() async throws -> NativeDeviceLinkBody {
            let target = Int(ravenRecvCounter)
            try await waitUntil("mac frame \(target)") { relay.sentFrames.count >= target }
            let opened = try NativeDeviceLinkEnvelope.open(
                relay.sentFrames[target - 1].frame, expectedCounter: ravenRecvCounter,
                now: nowMS, material: ravenMaterial
            )
            ravenRecvCounter += 1
            guard case .message(let body) = opened else { fatalError("Unexpected opened: \(opened)") }
            return body
        }

        // Initial probe: listProjects -> projects(supportsModels: true) -> listModels -> models.
        guard case .listProjects(let projReq) = try await nextFromMac() else { return XCTFail("Expected listProjects") }
        try deliverFromRaven(.projects(requestId: projReq, projects: [.init(id: "p1", name: "Main")], supportsModels: true))
        guard case .listModels(let modReq) = try await nextFromMac() else { return XCTFail("Expected listModels") }
        try deliverFromRaven(.models(requestId: modReq, models: [
            .init(id: "m-fast", name: "Stub Fast", provider: "stub"),
            .init(id: "m-deep", name: "Stub Deep", provider: "stub"),
        ], defaultModelId: "m-fast"))
        try await waitUntil("online with models") {
            controller.presenceStatus == .online && controller.models.count == 2 && controller.canSend
        }

        controller.selectModel("m-deep")
        XCTAssertEqual(controller.selectedModel?.id, "m-deep")

        // Run 1: start_expired restores draft and allows retry.
        controller.draft = "Check status"
        controller.sendDraft()
        XCTAssertEqual(controller.draft, "")
        XCTAssertTrue(controller.isThinking)
        guard case .start(let expiredRunID, _, "p1", .askForApproval, "Check status", "m-deep") = try await nextFromMac() else {
            return XCTFail("Expected start for run 1")
        }
        try deliverFromRaven(.error(runId: expiredRunID, code: .startExpired))
        try await waitUntil("start_expired handled") {
            controller.activeRun == nil && controller.draft == "Check status" && controller.lastStartExpiredPrompt == "Check status"
        }

        // Run 2: retry, stream, approval (pauses status), late error from expiredRunID ignored.
        controller.retryExpiredPrompt()
        guard case .start(let run2ID, _, "p1", .askForApproval, "Check status", "m-deep") = try await nextFromMac() else {
            return XCTFail("Expected start for run 2")
        }
        XCTAssertNil(controller.chatError)
        try deliverFromRaven(.started(runId: run2ID))
        try await waitUntil("run2 admitted & thinking") { controller.isWorking && controller.isThinking }

        // Late error from run 1 MUST NOT clear run 2 or set chatError.
        try deliverFromRaven(.error(runId: expiredRunID, code: .deviceOff))
        try deliverFromRaven(.finished(runId: expiredRunID, reason: .failed))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.activeRun?.id, run2ID)
        XCTAssertNil(controller.chatError)

        // Approval request sets presenceStatus to .paused.
        let approvalDeadline = nowMS + 60_000
        try deliverFromRaven(.approval(runId: run2ID, approvalId: "ap-1", summary: "Run echo synthetic", deadline: approvalDeadline))
        try await waitUntil("approval shown & paused") { controller.hasPendingApproval && controller.presenceStatus == .paused }

        controller.decide(approvalID: "ap-1", allow: true)
        guard case .decision(run2ID, "ap-1", true) = try await nextFromMac() else { return XCTFail("Expected decision") }
        try deliverFromRaven(.approvalResult(runId: run2ID, approvalId: "ap-1", allow: true))
        try await waitUntil("approval resolved") { !controller.hasPendingApproval && controller.presenceStatus == .online }

        // Streamed reply clears isThinking; duplicate frame is deduplicated.
        let replyFrame = try NativeDeviceLinkEnvelope.seal(.reply(runId: run2ID, text: "Hello "), counter: ravenSendCounter, timestamp: nowMS, material: ravenMaterial)
        ravenSendCounter += 1
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: ravenMaterial.linkId, frame: replyFrame))
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: ravenMaterial.linkId, frame: replyFrame))
        try await waitUntil("first reply chunk") {
            !controller.isThinking && controller.messages.contains { $0.id == "reply:\(run2ID)" && $0.text == "Hello " }
        }
        try deliverFromRaven(.reply(runId: run2ID, text: "world"))
        try deliverFromRaven(.finished(runId: run2ID, reason: .complete))
        try await waitUntil("run2 finished") { controller.activeRun == nil }
        XCTAssertEqual(controller.messages.first { $0.id == "reply:\(run2ID)" }?.text, "Hello world")
        XCTAssertNil(controller.chatError)
    }

    // MARK: - 5. Reconnect & visibility persistence

    func testAuthenticatedCounterGapKeepsClassicLinkAndEndsInterruptedRun() async throws {
        let storage = InMemoryStorage()
        let (controller, relay, ravenMaterial, now) = try await makeLinkedController(storage: storage)
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        try await waitUntil("project probe sent") { !relay.sentFrames.isEmpty }
        let probe = try NativeDeviceLinkEnvelope.open(relay.sentFrames[0].frame,
            expectedCounter: 1, now: nowMS, material: ravenMaterial)
        guard case .message(.listProjects(let requestID)) = probe else {
            return XCTFail("Expected project probe")
        }
        let projectFrame = try NativeDeviceLinkEnvelope.seal(
            .projects(requestId: requestID, projects: [.init(id: "p1", name: "Main")], supportsModels: false),
            counter: 1, timestamp: nowMS, material: ravenMaterial)
        relay.emit(.frame(id: "project", linkID: ravenMaterial.linkId, frame: projectFrame))
        try await waitUntil("project becomes available") { controller.canSend && relay.acknowledged.contains("project") }

        controller.send(prompt: "Keep the link")
        let interruptedID = try XCTUnwrap(controller.activeRun?.id)
        try await waitUntil("one Start sent") { relay.sentFrames.count >= 2 }
        let sentCount = relay.sentFrames.count
        relay.emit(.frame(id: "bad", linkID: ravenMaterial.linkId, frame: "not-authenticated"))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(relay.acknowledged.contains("bad"))
        XCTAssertTrue(controller.isLinked)

        // Counter 2 was lost while this Mac was away. Counter 3 is authentic,
        // but its reply must not be applied to the interrupted run.
        let recovered = try NativeDeviceLinkEnvelope.seal(.reply(runId: interruptedID, text: "late reply"),
            counter: 3, timestamp: nowMS, material: ravenMaterial)
        relay.emit(.frame(id: "recovered", linkID: ravenMaterial.linkId, frame: recovered))
        try await waitUntil("gap is recovered") {
            relay.acknowledged.contains("recovered") && controller.activeRun == nil
        }
        XCTAssertTrue(controller.isLinked)
        XCTAssertTrue(controller.chatError?.contains("interrupted") == true)
        XCTAssertFalse(controller.messages.contains { $0.text.contains("late reply") })
        XCTAssertEqual(relay.sentFrames.count, sentCount)
        let saved = try XCTUnwrap(storage.load())
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        let link = try XCTUnwrap(state["link"] as? [String: Any])
        XCTAssertEqual((link["receiveCounter"] as? NSNumber)?.uint64Value, 4)
        XCTAssertNotNil(link["receiveIssue"])

        relay.emit(.frame(id: "replay", linkID: ravenMaterial.linkId, frame: recovered))
        try await waitUntil("duplicate is acknowledged") { relay.acknowledged.contains("replay") }
        XCTAssertNil(controller.activeRun)
        XCTAssertEqual(relay.sentFrames.count, sentCount)
    }

    func testRetainedCorruptClassicFrameIsAcknowledgedAfterAuthenticatedGap() async throws {
        let storage = InMemoryStorage()
        let (controller, relay, material, now) = try await makeLinkedController(storage: storage)
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        // Keep the queue order explicit: counter 1 is missing; this accepted delivery
        // is damaged, then a genuine counter 3 frame arrives on the same stream.
        let sealed = try NativeDeviceLinkEnvelope.seal(.reply(runId: UUID().uuidString.lowercased(), text: "damaged"),
            counter: 2, timestamp: nowMS, material: material)
        let damaged = (sealed.first == "A" ? "B" : "A") + String(sealed.dropFirst())
        for _ in 0..<6 {
            relay.emit(.frame(id: "retained-bad", linkID: material.linkId, frame: damaged))
        }
        try await waitUntil("failed delivery observed") {
            guard let data = try? storage.load(),
                  let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let link = state["link"] as? [String: Any] else { return false }
            return link["receiveIssue"] as? String == "frameNotAuthenticated"
        }
        XCTAssertNotEqual(controller.statusText, "Pair again", "redelivery of one stable payload must not consume the failure budget")
        XCTAssertFalse(relay.acknowledged.contains("retained-bad"))

        let good = try NativeDeviceLinkEnvelope.seal(.reply(runId: UUID().uuidString.lowercased(), text: "later"),
            counter: 3, timestamp: nowMS, material: material)
        relay.emit(.frame(id: "later-good", linkID: material.linkId, frame: good))
        try await waitUntil("authenticated advance releases exact older delivery") {
            relay.acknowledged.contains("later-good") && relay.acknowledged.contains("retained-bad")
        }
        XCTAssertEqual(relay.acknowledged.filter { $0 == "retained-bad" }.count, 1)
        XCTAssertNotEqual(controller.statusText, "Pair again")
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.load())) as? [String: Any])
        let link = try XCTUnwrap(state["link"] as? [String: Any])
        XCTAssertEqual((link["receiveCounter"] as? NSNumber)?.uint64Value, 4)
    }

    func testClassicLargeGapNeedsPairingAfterDistinctFailuresButCanRecover() async throws {
        let storage = InMemoryStorage()
        let (controller, relay, material, now) = try await makeLinkedController(storage: storage)
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        for counter in 66...68 {
            let frame = try NativeDeviceLinkEnvelope.seal(
                .reply(runId: UUID().uuidString.lowercased(), text: "outside window"),
                counter: UInt64(counter), timestamp: nowMS, material: material)
            relay.emit(.frame(id: "far-\(counter)", linkID: material.linkId, frame: frame))
        }
        try await waitUntil("bounded distinct failures surface Pair again") { controller.statusText == "Pair again" }
        XCTAssertTrue(controller.isLinked, "keys remain installed pending genuine recovery or explicit unlink")
        XCTAssertEqual(controller.statusText, "Pair again")
        XCTAssertFalse(controller.canSend)
        XCTAssertFalse(relay.acknowledged.contains("far-66"))
        XCTAssertFalse(relay.acknowledged.contains("far-67"))
        XCTAssertFalse(relay.acknowledged.contains("far-68"))
        let before = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.load())) as? [String: Any])
        let beforeLink = try XCTUnwrap(before["link"] as? [String: Any])
        XCTAssertEqual((beforeLink["receiveCounter"] as? NSNumber)?.uint64Value, 1)
        XCTAssertNotNil(beforeLink["material"])

        let recovered = try NativeDeviceLinkEnvelope.seal(
            .reply(runId: UUID().uuidString.lowercased(), text: "recovered"),
            counter: 2, timestamp: nowMS, material: material)
        relay.emit(.frame(id: "valid-after-warning", linkID: material.linkId, frame: recovered))
        try await waitUntil("genuine frame recovers despite Pair again display") {
            relay.acknowledged.contains("valid-after-warning") && controller.statusText != "Pair again"
        }
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.load())) as? [String: Any])
        let afterLink = try XCTUnwrap(after["link"] as? [String: Any])
        XCTAssertEqual((afterLink["receiveCounter"] as? NSNumber)?.uint64Value, 3)
        let beforeMaterial = try JSONSerialization.data(withJSONObject: XCTUnwrap(beforeLink["material"]), options: [.sortedKeys])
        let afterMaterial = try JSONSerialization.data(withJSONObject: XCTUnwrap(afterLink["material"]), options: [.sortedKeys])
        XCTAssertEqual(afterMaterial, beforeMaterial)
    }

    func testClassicFailedCleanupAckSurvivesControllerRestart() async throws {
        let storage = InMemoryStorage()
        let (controller, relay, material, now) = try await makeLinkedController(storage: storage)
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        let sealed = try NativeDeviceLinkEnvelope.seal(.reply(runId: UUID().uuidString.lowercased(), text: "damaged"),
            counter: 2, timestamp: nowMS, material: material)
        let damaged = (sealed.first == "A" ? "B" : "A") + String(sealed.dropFirst())
        relay.failAcknowledgementOnceFor = "retained-bad"
        relay.emit(.frame(id: "retained-bad", linkID: material.linkId, frame: damaged))
        let good = try NativeDeviceLinkEnvelope.seal(.reply(runId: UUID().uuidString.lowercased(), text: "later"),
            counter: 3, timestamp: nowMS, material: material)
        relay.emit(.frame(id: "later-good", linkID: material.linkId, frame: good))
        try await waitUntil("authenticated counter durably advanced") {
            guard let data = try? storage.load(),
                  let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let link = state["link"] as? [String: Any] else { return false }
            return (link["receiveCounter"] as? NSNumber)?.uint64Value == 4 && relay.failedAcknowledgements.contains("retained-bad")
        }
        XCTAssertTrue(controller.isLinked)
        XCTAssertFalse(relay.acknowledged.contains("retained-bad"))

        // Simulate the next process with the same persisted Keychain blob and the
        // relay's exact, still unacknowledged delivery ID. No counter is reopened.
        let resumed = NativeRavenController(storage: storage, defaults: makeDefaults(), now: { now })
        let resumedRelay = MockRavenRelay(binding: relay.binding)
        resumedRelay.listedLinks = [NativeDeviceLinkRelayLink(linkID: material.linkId, createdAt: now)]
        resumed.attachRelayForTesting(resumedRelay)
        resumedRelay.emit(.ready)
        try await waitUntil("resumed stream ready") { resumed.isConnected }
        resumedRelay.emit(.frame(id: "retained-bad", linkID: material.linkId, frame: damaged))
        try await waitUntil("persisted exact refused ID is cleaned") {
            resumedRelay.acknowledged.contains("retained-bad")
        }
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(storage.load())) as? [String: Any])
        let link = try XCTUnwrap(state["link"] as? [String: Any])
        XCTAssertEqual((link["receiveCounter"] as? NSNumber)?.uint64Value, 4)
    }

    func testClassicRepeatedDamagedBytesUseOneCounterAndNeverForcePairAgain() async throws {
        let clock = RavenTestClock()
        let (controller, relay, material, now) = try await makeLinkedController(fastBackoff: true, clock: clock)
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        let sealed = try NativeDeviceLinkEnvelope.seal(.reply(runId: UUID().uuidString.lowercased(), text: "damaged"),
            counter: 1, timestamp: nowMS, material: material)
        let damaged = (sealed.first == "A" ? "B" : "A") + String(sealed.dropFirst())
        let good = try NativeDeviceLinkEnvelope.seal(.reply(runId: UUID().uuidString.lowercased(), text: "good"),
            counter: 2, timestamp: nowMS, material: material)
        // Raven lost the first send response and posted the same sealed bytes again.
        let rows: [NativeDeviceLinkEvent] = [
            .frame(id: "damaged-1", linkID: material.linkId, frame: damaged),
            .frame(id: "damaged-2", linkID: material.linkId, frame: damaged)
        ]
        rows.forEach(relay.emit)
        relay.emit(.frame(id: "good", linkID: material.linkId, frame: good))
        try await waitUntil("good frame acknowledged") { relay.acknowledged.contains("good") }
        XCTAssertEqual(Set(relay.acknowledged).intersection(["damaged-1", "damaged-2"]), ["damaged-1", "damaged-2"],
                       "Both copies used the one skipped counter")
        try await reconnectThreeTimes(controller, relay, clock, rows: [("damaged-1", rows[0]), ("damaged-2", rows[1])])
        XCTAssertNotEqual(controller.statusText, "Pair again")
        XCTAssertFalse(controller.needsPairing)
    }

    func testClassicLeftoverOutsideAnyGapStaysQueuedWithoutForcingPairAgain() async throws {
        let clock = RavenTestClock()
        let (controller, relay, material, now) = try await makeLinkedController(fastBackoff: true, clock: clock)
        let nowMS = Int64(now.timeIntervalSince1970 * 1_000)
        let unreadable = NativeDeviceLinkCrypto.base64url(Data(repeating: 9, count: 80))
        let row = NativeDeviceLinkEvent.frame(id: "leftover", linkID: material.linkId, frame: unreadable)
        relay.emit(row)
        relay.emit(.frame(id: "good", linkID: material.linkId, frame: try NativeDeviceLinkEnvelope.seal(
            .reply(runId: UUID().uuidString.lowercased(), text: "good"), counter: 1, timestamp: nowMS, material: material)))
        try await waitUntil("good frame acknowledged") { relay.acknowledged.contains("good") }
        try await reconnectThreeTimes(controller, relay, clock, rows: [("leftover", row)])
        XCTAssertFalse(controller.needsPairing, "Raven authenticated a frame after this row")
        XCTAssertFalse(relay.acknowledged.contains("leftover"), "Nothing proves this row is safe to discard")

        for value in 20...22 {
            relay.emit(.frame(id: "new-\(value)", linkID: material.linkId,
                              frame: NativeDeviceLinkCrypto.base64url(Data(repeating: UInt8(value), count: 80))))
        }
        try await waitUntil("a genuinely stuck link still says so") { controller.statusText == "Pair again" }
    }

    /// Each round is long enough apart to count toward the repair advisory.
    private func reconnectThreeTimes(_ controller: NativeRavenController, _ relay: MockRavenRelay, _ clock: RavenTestClock,
                                     rows: [(id: String, event: NativeDeviceLinkEvent)]) async throws {
        for round in 0..<3 {
            clock.advance(6)
            let opened = relay.receiveCallCount
            relay.finishStream()
            relay.emit(.ready)
            for row in rows where !relay.acknowledged.contains(row.id) { relay.emit(row.event) }
            // Events are handled in order, so this pairing notice marks the end of the round.
            let marker = "round-\(round)"
            relay.emit(.linked(id: marker, linkID: try XCTUnwrap(controller.linkedAgent?.linkID)))
            try await waitUntil("round \(round) handled") {
                relay.receiveCallCount == opened + 1 && relay.acknowledged.contains(marker)
            }
        }
    }

    func testReconnectReattachesAndShowRavenPersists() async throws {
        let storage = InMemoryStorage()
        let defaults = makeDefaults()
        let (controller, relay, ravenMaterial, _) = try await makeLinkedController(storage: storage, defaults: defaults, fastBackoff: true)
        try await waitUntil("initial ready") { controller.isConnected }

        controller.draft = "Keep a linked Raven draft."
        controller.ravenVisibilityEnabled = false
        XCTAssertFalse(controller.shouldShowInSidebar(advertisesRavenCapability: true))
        let reloaded = NativeRavenController(storage: storage, defaults: defaults)
        XCTAssertTrue(reloaded.isLinked)
        XCTAssertFalse(reloaded.ravenVisibilityEnabled)

        let hiddenReceiveCount = relay.receiveCallCount
        relay.finishStream(throwing: NativeDeviceLinkRelayError.streamInterrupted)
        try await waitUntil("hidden paired transport stops") { !controller.isConnected }
        let hiddenSentCount = relay.sentFrames.count
        controller.refreshProjects()
        controller.refreshModels()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(relay.receiveCallCount, hiddenReceiveCount)
        XCTAssertEqual(relay.sentFrames.count, hiddenSentCount)
        XCTAssertTrue(controller.isLinked)
        XCTAssertTrue(relay.revoked.isEmpty)

        relay.listedLinks = []
        relay.emit(.ready)
        controller.ravenVisibilityEnabled = true
        try await waitUntil("showing Raven reopens and attaches") {
            controller.isConnected && relay.attached.contains { $0.linkID == ravenMaterial.linkId && $0.role == "phone" }
        }
        XCTAssertEqual(controller.draft, "Keep a linked Raven draft.")

        controller.ravenVisibilityEnabled = false
        controller.unlink()
        XCTAssertFalse(controller.isLinked)
        XCTAssertFalse(controller.ravenVisibilityEnabled)
        XCTAssertEqual(defaults.object(forKey: NativeRavenController.showRavenDefaultsKey) as? Bool, false)
        try await waitUntil("explicit unlink still revokes") { relay.revoked.contains(ravenMaterial.linkId) }
    }

    func testUnlinkedProfileStartsOffAndOnlyAnExplicitChoiceStartsTheRelay() async throws {
        let defaults = makeDefaults()
        let storage = InMemoryStorage()
        let key = NativeRavenController.showRavenDefaultsKey
        XCTAssertFalse(NativeRavenController(storage: storage, defaults: defaults).ravenVisibilityEnabled)
        let restarted = NativeRavenController(storage: storage, defaults: defaults)
        XCTAssertFalse(restarted.ravenVisibilityEnabled)
        XCTAssertNil(defaults.object(forKey: key))

        let relay = MockRavenRelay(binding: try makeBinding())
        restarted.attachRelayForTesting(relay)
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(relay.receiveCallCount, 0)
        XCTAssertTrue(relay.sentFrames.isEmpty)
        XCTAssertFalse(restarted.shouldShowInSidebar(advertisesRavenCapability: true))

        restarted.ravenVisibilityEnabled = true
        try await waitUntil("the opted-in relay connects") { restarted.isConnected }
        let onRestart = NativeRavenController(storage: storage, defaults: defaults)
        XCTAssertTrue(onRestart.ravenVisibilityEnabled)
        XCTAssertFalse(onRestart.shouldShowInSidebar(advertisesRavenCapability: true))
        restarted.suspendConnection()
    }

    func testConfirmedLegacyLinkRestoresVisibilityOnceAndKeepsSavedOff() async throws {
        let storage = InMemoryStorage()
        let defaults = makeDefaults()
        let (linked, _, _, _) = try await makeLinkedController(storage: storage, defaults: defaults)
        linked.suspendConnection()
        let key = NativeRavenController.showRavenDefaultsKey
        defaults.removeObject(forKey: key)
        let savedLink = try XCTUnwrap(storage.load())

        let migrated = NativeRavenController(storage: storage, defaults: defaults)
        XCTAssertTrue(migrated.ravenVisibilityEnabled)
        XCTAssertTrue(migrated.isLinked)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, true)
        XCTAssertTrue(NativeRavenController(storage: storage, defaults: defaults).ravenVisibilityEnabled)

        migrated.ravenVisibilityEnabled = false
        let restarted = NativeRavenController(storage: storage, defaults: defaults)
        XCTAssertFalse(restarted.ravenVisibilityEnabled)
        XCTAssertTrue(restarted.isLinked)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
        XCTAssertEqual(try storage.load(), savedLink)
    }

    // MARK: - 6. Stream multiplexer & relay controller actions

    func testStreamMultiplexerSharesSingleStreamAndCoalescesAcks() async throws {
        let binding = try makeBinding()
        let upstream = MockRavenRelay(binding: binding)
        let mux = NativeDeviceLinkStreamMultiplexer(upstream: upstream)
        let hostClient = mux.makeClient()
        let ravenClient = mux.makeClient()

        let box = EventBox()
        let deliveryID = UUID().uuidString.lowercased()
        let linkID = makeOfferID()

        let t1 = Task {
            try await hostClient.receive { event in
                await box.record("host:\(event)")
                if case .revoked(let id, _) = event {
                    try await hostClient.acknowledge(id: id)
                }
            }
        }
        defer { t1.cancel() }
        try await waitUntil("upstream stream opened") { upstream.receiveCallCount == 1 }
        upstream.emit(.ready)
        try await waitUntil("host ready") { await box.count() == 1 }

        let t2 = Task {
            try await ravenClient.receive { event in
                await box.record("raven:\(event)")
                if case .revoked(let id, _) = event {
                    try await ravenClient.acknowledge(id: id)
                }
            }
        }
        defer { t2.cancel() }
        try await waitUntil("shared stream reopened for the late Raven subscriber") { upstream.receiveCallCount == 2 }
        upstream.emit(.ready)
        try await waitUntil("both ready on the replacement stream") { await box.count() == 3 }

        upstream.emit(.revoked(id: deliveryID, linkID: linkID))
        try await waitUntil("both received revoked") { await box.count() == 5 }
        try await waitUntil("single coalesced ack") { upstream.acknowledged.count == 1 }
        XCTAssertEqual(upstream.acknowledged, [deliveryID])
        XCTAssertEqual(upstream.receiveCallCount, 2)
    }

    func testLatePhoneHostReceivesUnacknowledgedFramesInRelayOrder() async throws {
        let upstream = MockRavenRelay(binding: try makeBinding())
        let multiplexer = NativeDeviceLinkStreamMultiplexer(upstream: upstream)
        let phoneHost = multiplexer.makeClient()
        let raven = multiplexer.makeClient()
        let ravenEvents = EventBox()
        let phoneEvents = EventBox()
        let linkID = makeOfferID()
        let first = NativeDeviceLinkEvent.frame(id: "first", linkID: linkID, frame: "queued-during-upgrade")
        let second = NativeDeviceLinkEvent.frame(id: "second", linkID: linkID, frame: "fresh-project-request")

        let ravenTask = Task {
            try await raven.receive { event in
                if case .frame(let id, _, _) = event { await ravenEvents.record(id) }
            }
        }
        defer { ravenTask.cancel() }
        try await waitUntil("Raven opened the shared stream") { upstream.receiveCallCount == 1 }
        upstream.emit(.ready)
        upstream.emit(first)
        try await waitUntil("first frame advanced the relay cursor") { await ravenEvents.count() == 1 }
        XCTAssertTrue(upstream.acknowledged.isEmpty)

        let phoneTask = Task {
            try await phoneHost.receive { event in
                switch event {
                case .ready:
                    await phoneEvents.record("ready")
                case .frame(let id, _, _):
                    await phoneEvents.record(id)
                    try await phoneHost.acknowledge(id: id)
                default:
                    break
                }
            }
        }
        defer { phoneTask.cancel() }
        try await waitUntil("the shared stream reopened from the unacknowledged queue") {
            upstream.receiveCallCount == 2
        }
        guard upstream.receiveCallCount == 2 else { return }

        // The first delivery is still pending at the relay. A new stream sees
        // it before the later request. The original stream could only see the latter.
        upstream.emit(.ready)
        upstream.emit(first)
        upstream.emit(second)
        try await waitUntil("both project deliveries acknowledged in order") { upstream.acknowledged.count == 2 }
        let received = await phoneEvents.values()
        XCTAssertEqual(received, ["ready", "first", "second"])
        XCTAssertEqual(upstream.acknowledged, ["first", "second"])
    }

    func testRelayOffersClaimAndPhoneAttachment() async throws {
        let issuer = try NativeIssuer(Self.testOrigin)
        let sessionID = UUID()
        let account = try NativeAccount(ownerId: "owner-1", displayName: "QA", email: "qa@example.test")
        let expiresAt = Date().addingTimeInterval(3600)
        let session = try NativeSession(issuer: issuer, sessionId: sessionID, account: account,
                                        expiresAt: expiresAt, capabilities: NativeCapability.allCases,
                                        consentScopes: [.deviceLink])
        let offerID = makeOfferID()
        let challengeID = makeOfferID()
        let accountBinding = NativeDeviceLinkRelay.accountBinding(for: session)
        let signingKey = Curve25519.Signing.PrivateKey()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let offerExpiry = formatter.string(from: Date().addingTimeInterval(180))
        let challengeExpiry = Int64(Date().addingTimeInterval(60).timeIntervalSince1970 * 1_000)

        let transport = StubHTTPTransport { request in
            let url = request.url!
            if request.httpMethod == "GET", url.query == "action=offers" {
                let json = "{\"offers\":[{\"linkId\":\"\(offerID)\",\"accountBinding\":\"\(accountBinding)\",\"expiresAt\":\"\(offerExpiry)\"}]}"
                return NativeHTTPResult(statusCode: 200, url: url, mimeType: "application/json", data: Data(json.utf8))
            }
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
            switch body["action"] {
            case "claim":
                let json = "{\"linkId\":\"\(offerID)\",\"accountBinding\":\"\(accountBinding)\",\"expiresAt\":\"\(offerExpiry)\"}"
                return NativeHTTPResult(statusCode: 200, url: url, mimeType: "application/json", data: Data(json.utf8))
            case "attachment-challenge":
                let json = "{\"challengeId\":\"\(challengeID)\",\"role\":\"phone\",\"expiresAt\":\(challengeExpiry),\"generation\":1}"
                return NativeHTTPResult(statusCode: 200, url: url, mimeType: "application/json", data: Data(json.utf8))
            case "attachment-complete":
                let pub = NativeDeviceLinkCrypto.base64url(signingKey.publicKey.rawRepresentation)
                let transcript = [
                    "fusion-device-link-attachment-v1", issuer.rawValue, accountBinding, offerID,
                    "phone", sessionID.uuidString.lowercased(), pub, challengeID, String(challengeExpiry), "1",
                ].joined(separator: "\n")
                let sig = try NativeDeviceLinkCrypto.decodeBase64url(body["signature"]!, expectedLength: 64)
                XCTAssertTrue(signingKey.publicKey.isValidSignature(sig, for: Data(transcript.utf8)))
                return NativeHTTPResult(statusCode: 200, url: url, mimeType: "application/json", data: Data("{\"attached\":true}".utf8))
            default:
                XCTFail("Unexpected action: \(body)")
                return NativeHTTPResult(statusCode: 400, url: url, mimeType: "application/json", data: Data("{}".utf8))
            }
        }

        let grant = NativeSessionGrant(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
        let relay = NativeDeviceLinkRelay(grant: grant, transport: transport, authorize: {})
        let listed = try await relay.offers()
        XCTAssertEqual(listed.map(\.linkID), [offerID])
        let claimed = try await relay.claim(linkID: offerID)
        XCTAssertEqual(claimed.linkID, offerID)
        try await relay.attach(linkID: offerID, identity: signingKey, role: "phone")
        XCTAssertEqual(KeychainNativeDeviceLinkSecretStorage().accountName, "computer")
        XCTAssertEqual(KeychainNativeDeviceLinkSecretStorage(accountName: NativeRavenController.keychainAccount).accountName, "raven-controller")
    }

    // MARK: - 7. Reduced-motion UI smoke render

    func testViewsRenderUnderReducedMotion() {
        let states: [NativeRavenController.PairingState] = [
            .entering(offers: [], isLoadingOffers: false),
            .claiming,
            .comparing(words: ["amberacorn", "briskbay", "calmcloud", "dawndune"], offerID: makeOfferID(), expiresAt: Date().addingTimeInterval(120)),
            .waitingForRaven(offerID: makeOfferID(), expiresAt: Date().addingTimeInterval(120)),
            .linked,
            .failed(.expired),
        ]
        for state in states {
            let controller = NativeRavenController.preview(pairingState: state)
            let host = NSHostingView(rootView: NativeRavenPairingSheet(controller: controller).environment(\.fusionMotionDisabled, true))
            host.frame = NSRect(x: 0, y: 0, width: 440, height: 420)
            host.layoutSubtreeIfNeeded()
        }
        let chatController = NativeRavenController.preview(
            status: .paused,
            messages: [
                .init(id: "u1", text: "Hello Raven", kind: .user),
                .init(id: "r1", text: "Ready to run the check.", kind: .reply(isStreaming: false)),
                .init(id: "a1", text: "Run synthetic check", kind: .approval(id: "ap1", deadline: Date().addingTimeInterval(90), result: nil)),
            ],
            models: [.init(id: "stub", name: "Stub Model", provider: "stub")]
        )
        let chatHost = NSHostingView(rootView: NativeRavenChatView(controller: chatController).environment(\.fusionMotionDisabled, true))
        chatHost.frame = NSRect(x: 0, y: 0, width: 720, height: 600)
        chatHost.layoutSubtreeIfNeeded()
    }

    // MARK: - 8. Opt-in end-to-end loopback against web-d10 relay + apps/raven

    func testLoopbackEndToEndAgainstWebRelayAndRaven() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_78W_LOOPBACK_FILE"], !path.isEmpty else {
            throw XCTSkip("Set FUSION_78W_LOOPBACK_FILE to run the loopback relay + Raven E2E test.")
        }
        let raw = try Data(contentsOf: URL(fileURLWithPath: path))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: String])
        let issuer = try NativeIssuer(XCTUnwrap(json["issuer"]))
        let sessionID = try XCTUnwrap(UUID(uuidString: XCTUnwrap(json["sessionId"])))
        let ownerID = try XCTUnwrap(json["ownerId"])
        let qrPayload = try XCTUnwrap(json["qrPayload"])

        let account = try NativeAccount(ownerId: ownerID, displayName: "Synthetic QA", email: "qa-78w@example.test")
        let session = try NativeSession(
            issuer: issuer, sessionId: sessionID, account: account,
            expiresAt: Date().addingTimeInterval(3600),
            capabilities: NativeCapability.allCases, consentScopes: [.deviceLink]
        )
        let grant = NativeSessionGrant(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "B", count: 43)))
        let relay = try NativeDeviceLinkRelay(fixtureGrant: grant)

        let controller = NativeRavenController(storage: InMemoryStorage(), defaults: makeDefaults())
        controller.ravenVisibilityEnabled = true
        controller.attachRelayForTesting(relay, origin: issuer.rawValue)
        try await waitUntil("SSE stream connected", timeout: 5.0) { controller.isConnected }

        controller.submitQRText(qrPayload)
        try await waitUntil("paired and linked", timeout: 8.0) { controller.pairingState == .linked && controller.isLinked }
        try await waitUntil("Raven online with stub model", timeout: 8.0) {
            controller.presenceStatus == .online && controller.canSend && controller.supportsModels &&
                controller.models.contains(where: { $0.name == "Stub Fast" })
        }

        controller.send(prompt: "Hello synthetic Raven")
        try await waitUntil("approval requested from Raven", timeout: 8.0) {
            controller.hasPendingApproval && controller.presenceStatus == .paused
        }
        guard let approvalMsg = controller.messages.first(where: {
            if case .approval = $0.kind { return true }
            return false
        }), case .approval(let approvalID, _, nil) = approvalMsg.kind else {
            return XCTFail("Expected pending approval message")
        }

        controller.decide(approvalID: approvalID, allow: true)
        try await waitUntil("run finished with synthetic reply", timeout: 8.0) {
            controller.activeRun == nil && controller.messages.contains {
                if case .reply(false) = $0.kind { return $0.text == "Synthetic reply from Raven." }
                return false
            }
        }
        XCTAssertNil(controller.chatError)
        XCTAssertEqual(controller.presenceStatus, .online)
    }

    // MARK: - Helpers

    private func makeLinkedController(
        storage: InMemoryStorage = InMemoryStorage(),
        defaults: UserDefaults? = nil,
        fastBackoff: Bool = false,
        clock: RavenTestClock = RavenTestClock()
    ) async throws -> (NativeRavenController, MockRavenRelay, NativeDeviceLinkMaterial, Date) {
        let binding = try makeBinding()
        let offerID = makeOfferID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let expiresAt = now.addingTimeInterval(180)
        let ravenPairing = try NativeDeviceLinkPairing(identity: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        let display = try ravenPairing.begin(
            origin: Self.testOrigin, accountBinding: binding.accountBinding,
            offerId: offerID, expiresAt: Int64(expiresAt.timeIntervalSince1970 * 1_000),
            now: Int64(now.timeIntervalSince1970 * 1_000)
        )
        let relay = MockRavenRelay(binding: binding)
        relay.confirmReturnsLinked = true
        relay.offerToClaim = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expiresAt)
        relay.listedLinks = [NativeDeviceLinkRelayLink(linkID: offerID, createdAt: now)]

        let controller = NativeRavenController(
            storage: storage,
            defaults: defaults ?? makeDefaults(),
            now: { now.addingTimeInterval(clock.offset) },
            sleep: { _ in try await Task.sleep(for: fastBackoff ? .milliseconds(25) : .seconds(60)) }
        )
        controller.ravenVisibilityEnabled = true
        controller.attachRelayForTesting(relay)
        relay.emit(.ready)
        try await waitUntil("ready") { controller.isConnected }
        controller.submitQRText(display.qrPayload)
        try await waitUntil("proof sent") { relay.sentFrames.count == 1 }
        guard case .completed(let proof, let ravenMaterial) = try ravenPairing.receive(
            relay.sentFrames[0].frame, offerId: offerID, now: Int64(now.timeIntervalSince1970 * 1_000)
        ) else { fatalError("Expected completed") }
        relay.sentFrames.removeAll()
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: proof))
        try await waitUntil("linked") { controller.isLinked }
        return (controller, relay, ravenMaterial, now)
    }
}

private final class RavenTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 0
    var offset: TimeInterval { lock.withLock { seconds } }
    func advance(_ value: TimeInterval) { lock.withLock { seconds += value } }
}

private actor EventBox {
    private var items: [String] = []
    func record(_ value: String) { items.append(value) }
    func count() -> Int { items.count }
    func values() -> [String] { items }
}

private final class InMemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func replace(_ data: Data, expected: Data?) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}

private final class MockRavenRelay: NativeDeviceLinkRelaying, @unchecked Sendable {
    let binding: NativeDeviceLinkBinding
    private let lock = NSLock()
    private var streamContinuation: AsyncThrowingStream<NativeDeviceLinkEvent, any Error>.Continuation?
    private var queuedEvents: [NativeDeviceLinkEvent] = []

    private var receiveCalls = 0
    private var acknowledgements: [String] = []
    private var failedAcks: [String] = []
    var failAcknowledgementOnceFor: String?
    var failedAcknowledgements: [String] { lock.withLock { failedAcks } }
    var receiveCallCount: Int { lock.withLock { receiveCalls } }
    var availableOffers: [NativeDeviceLinkOffer] = []
    var offerToClaim: NativeDeviceLinkOffer?
    var listedLinks: [NativeDeviceLinkRelayLink] = []
    var confirmReturnsLinked = true
    var claimed: [String] = []
    var confirmed: [String] = []
    var sentFrames: [(linkID: String, frame: String)] = []
    var attached: [(linkID: String, role: String)] = []
    var acknowledged: [String] { lock.withLock { acknowledgements } }
    var revoked: [String] = []

    init(binding: NativeDeviceLinkBinding) {
        self.binding = binding
    }

    func emit(_ event: NativeDeviceLinkEvent) {
        lock.withLock {
            if let cont = streamContinuation {
                cont.yield(event)
            } else {
                queuedEvents.append(event)
            }
        }
    }

    func finishStream(throwing error: (any Error)? = nil) {
        lock.withLock {
            if let error {
                streamContinuation?.finish(throwing: error)
            } else {
                streamContinuation?.finish()
            }
            streamContinuation = nil
        }
    }

    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        let stream = AsyncThrowingStream<NativeDeviceLinkEvent, any Error> { continuation in
            lock.withLock {
                receiveCalls += 1
                streamContinuation = continuation
                for pending in queuedEvents {
                    continuation.yield(pending)
                }
                queuedEvents.removeAll()
            }
        }
        for try await item in stream {
            try await event(item)
        }
    }

    func offer() async throws -> NativeDeviceLinkOffer { throw NativeDeviceLinkRelayError.invalidResponse }
    func offers() async throws -> [NativeDeviceLinkOffer] { availableOffers }
    func claim(linkID: String) async throws -> NativeDeviceLinkOffer {
        claimed.append(linkID)
        guard let offerToClaim, offerToClaim.linkID == linkID else {
            throw NativeDeviceLinkRelayError.http(status: 404, code: .unavailable)
        }
        return offerToClaim
    }
    func links() async throws -> [NativeDeviceLinkRelayLink] { listedLinks }
    func send(linkID: String, frame: String) async throws { sentFrames.append((linkID, frame)) }
    func confirm(linkID: String) async throws -> Bool {
        confirmed.append(linkID)
        return confirmReturnsLinked
    }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {
        try await attach(linkID: linkID, identity: identity, role: "desktop")
    }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws {
        attached.append((linkID, role))
    }
    func acknowledge(id: String) async throws {
        let shouldFail = lock.withLock { () -> Bool in
            if failAcknowledgementOnceFor == id {
                failAcknowledgementOnceFor = nil
                failedAcks.append(id)
                return true
            }
            acknowledgements.append(id)
            return false
        }
        if shouldFail { throw NativeDeviceLinkRelayError.streamInterrupted }
    }
    func revoke(linkID: String) async throws { revoked.append(linkID) }
}

private struct StubHTTPTransport: NativeHTTPTransport {
    let handler: @Sendable (URLRequest) throws -> NativeHTTPResult
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        try handler(request)
    }
}
