import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkPairingStateTests: XCTestCase {
    func testQueuedUnlinkSurvivesRestartAndUsesOriginalSignerOnNewSession() async throws {
        let clock = PairingStateClock()
        let original = try PairingStateRelay(clock: clock)
        let savedID = NativeDeviceLinkCrypto.base64url(Data(repeating: 80, count: 24))
        let vault = try PairingStateStorage(seededFor: original.binding, now: clock.now, savedLink: savedID)
        original.listedLinks = [savedID]
        let host = try makeHost(relay: original, clock: clock, storage: vault)
        try await waitUntil("original link attachment") { original.signingKey != nil }
        let signer = original.signingKey
        host.disconnectFixture()
        host.unlink(savedID)
        XCTAssertEqual(host.pendingUnlinkCount, 1)
        XCTAssertTrue(host.phones.isEmpty)
        XCTAssertTrue(original.revoked.isEmpty)

        let replacement = try PairingStateRelay(clock: clock, binding: .init(
            issuer: original.binding.issuer, sessionID: UUID(), accountBinding: original.binding.accountBinding))
        replacement.requireAttachmentForRevocation = true
        replacement.listedLinks = [savedID]
        replacement.offerResults = [.success(replacement.makeOffer())]
        let reopened = try makeHost(relay: replacement, clock: clock, storage: vault)
        defer { reopened.disconnectFixture() }
        try await waitUntil("queued unlink attaches and revokes") { reopened.pendingUnlinkCount == 0 }
        XCTAssertEqual(replacement.revoked, [savedID])
        XCTAssertEqual(replacement.signingKey, signer)
        XCTAssertTrue(try vault.snapshot().links.isEmpty)
        reopened.beginPairing()
        try await waitUntil("new invitation after old link revoked") { reopened.pairingState.isOffer }
        XCTAssertNotEqual(reopened.pairing?.id, savedID)
    }

    func testMissingStreamReconnectsForOneOfferRetry() async throws {
        let clock = PairingStateClock()
        let relay = try PairingStateRelay(clock: clock)
        relay.offerResults = [.failure(.http(status: 409, code: .streamRequired)),
                              .success(relay.makeOffer())]
        let host = try makeHost(relay: relay, clock: clock)
        defer { host.disconnectFixture() }

        host.beginPairing()
        XCTAssertEqual(host.pairingState, .preparing)
        try await waitUntil("stream reconnect and successful offer") {
            relay.receiveCount >= 2 && relay.offerCount == 2 && host.pairingState.isOffer
        }
        XCTAssertEqual(relay.offerCount, 2)
    }

    func testMissingStreamRetriesOnlyOnceAndReportsUnreachable() async throws {
        let clock = PairingStateClock()
        let relay = try PairingStateRelay(clock: clock)
        relay.offerResults = [.failure(.http(status: 409, code: .streamRequired)),
                              .failure(.http(status: 409, code: .streamRequired))]
        let host = try makeHost(relay: relay, clock: clock)
        defer { host.disconnectFixture() }

        host.beginPairing()
        try await waitUntil("bounded missing-stream retry fails") {
            host.pairingState == .failed(.unreachable)
        }
        XCTAssertEqual(relay.offerCount, 2)
    }

    func testQuotaFailureOffersCopyAndFreshRetryClearsStaleState() async throws {
        let clock = PairingStateClock()
        let relay = try PairingStateRelay(clock: clock)
        relay.offerResults = [.failure(.http(status: 429, code: .limit)),
                              .success(relay.makeOffer())]
        let host = try makeHost(relay: relay, clock: clock)
        defer { host.disconnectFixture() }

        host.beginPairing()
        try await waitUntil("quota failure") { host.pairingState == .failed(.limit) }
        XCTAssertFalse(NativeDeviceLinkHost.PairingFailure.limit.message.isEmpty)
        host.beginPairing()
        try await waitUntil("retry presents a fresh offer") {
            relay.offerCount == 2 && host.pairingState.isOffer
        }
        host.cancelPairing()
        XCTAssertEqual(host.pairingState, .idle)
    }

    func testPreparingBecomesOfferThenExpiresOnDeterministicClock() async throws {
        let clock = PairingStateClock()
        let relay = try PairingStateRelay(clock: clock)
        relay.offerResults = [.success(relay.makeOffer())]
        let host = try makeHost(relay: relay, clock: clock)
        defer { host.disconnectFixture() }

        host.beginPairing()
        XCTAssertEqual(host.pairingState, .preparing)
        try await waitUntil("offer presentation") { host.pairingState.isOffer }
        clock.advance(milliseconds: 300_001)
        try await waitUntil("expired offer is reported") {
            host.pairingState == .failed(.expired)
        }
        XCTAssertEqual(relay.offerCount, 1)
    }

    func testPreparingDeadlineReportsUnreachableWhileOfferHangs() async throws {
        let clock = PairingStateClock()
        let relay = try PairingStateRelay(clock: clock)
        relay.holdOffers = true
        let host = try makeHost(relay: relay, clock: clock)
        defer { host.disconnectFixture() }

        host.beginPairing()
        try await waitUntil("offer request starts") { relay.offerCount == 1 }
        XCTAssertEqual(host.pairingState, .preparing)
        clock.advance(milliseconds: 15_001)
        try await waitUntil("preparation deadline") {
            host.pairingState == .failed(.unreachable)
        }
        XCTAssertEqual(relay.offerCount, 1)
    }

    func testCancelOtherAttemptsRetiresOnlyLocalOfferAndPreservesSavedLink() async throws {
        let clock = PairingStateClock()
        let relay = try PairingStateRelay(clock: clock)
        let localOffer = NativeDeviceLinkCrypto.base64url(Data(repeating: 78, count: 24))
        let otherOffer = NativeDeviceLinkCrypto.base64url(Data(repeating: 79, count: 24))
        let savedLink = NativeDeviceLinkCrypto.base64url(Data(repeating: 80, count: 24))
        let storage = try PairingStateStorage(seededFor: relay.binding, now: clock.now,
                                              localOffer: localOffer, otherOffer: otherOffer,
                                              savedLink: savedLink)
        relay.listedLinks = [savedLink]
        relay.offerResults = [.failure(.http(status: 429, code: .limit)),
                              .success(relay.makeOffer())]
        let host = try makeHost(relay: relay, clock: clock, storage: storage)
        defer { host.disconnectFixture() }
        try await waitUntil("saved link is presented") { host.phones.map(\.id).contains(savedLink) }

        host.beginPairing()
        try await waitUntil("quota failure") { host.pairingState == .failed(.limit) }
        host.cancelOtherPairingAttempts()
        try await waitUntil("only the local offer is retired") { relay.revoked.contains(localOffer) }
        XCTAssertFalse(relay.revoked.contains(otherOffer))
        XCTAssertFalse(relay.revoked.contains(savedLink))
        XCTAssertEqual(host.phones.map(\.id), [savedLink])
        try await waitUntil("local retry presents a fresh offer") { host.pairingState.isOffer }
        XCTAssertEqual(relay.offerCount, 2)
        let saved = try storage.snapshot()
        XCTAssertNotNil(saved.links[savedLink])
        XCTAssertNotNil(saved.issuedOffers?[otherOffer])
        XCTAssertNil(saved.issuedOffers?[localOffer])
    }

    func testQRProofWaitsThroughOfferExpiryThenReportsPhoneDidNotFinish() async throws {
        let clock = PairingStateClock()
        let relay = try PairingStateRelay(clock: clock)
        let savedLink = NativeDeviceLinkCrypto.base64url(Data(repeating: 80, count: 24))
        let storage = try PairingStateStorage(seededFor: relay.binding, now: clock.now, savedLink: savedLink)
        relay.listedLinks = [savedLink]
        relay.offerResults = [.success(relay.makeOffer())]
        let host = try makeHost(relay: relay, clock: clock, storage: storage)
        defer { host.disconnectFixture() }

        host.beginPairing()
        try await waitUntil("QR offer presentation") { host.pairingState.isOffer }
        guard case .offer(let presentation) = host.pairingState else {
            return XCTFail("Expected an offer")
        }
        let frame = try makeQRPhoneProof(try XCTUnwrap(presentation.qrPayload),
                                         accountBinding: relay.binding.accountBinding)
        try await relay.emitPhone(frame, linkID: presentation.id)
        try await waitUntil("phone proof accepted but relay confirmation remains pending") {
            host.pairingState == .waitingForPhone && relay.sentLinks.contains(presentation.id)
        }
        clock.advance(milliseconds: 300_001)
        XCTAssertEqual(host.pairingState, .waitingForPhone)
        clock.advance(milliseconds: 10_000)
        try await waitUntil("unconfirmed phone deadline") {
            host.pairingState == .failed(.phoneDidNotFinish)
        }
        XCTAssertEqual(host.phones.map(\.id), [savedLink])
        XCTAssertFalse(relay.revoked.contains(savedLink))
        try await waitUntil("expired attempt is retired") { relay.revoked.contains(presentation.id) }
    }

    private func makeQRPhoneProof(_ payload: String, accountBinding: String) throws -> String {
        let qr = try NativeDeviceLinkWire.parseObject(Data(payload.utf8))
        let origin = try XCTUnwrap(qr["origin"] as? String)
        let offerID = try XCTUnwrap(qr["offerId"] as? String)
        let devicePublicKey = try NativeDeviceLinkCrypto.decodeBase64url(try XCTUnwrap(qr["devicePublicKey"] as? String),
                                                                          expectedLength: 32)
        let secret = try NativeDeviceLinkCrypto.decodeBase64url(try XCTUnwrap(qr["secret"] as? String),
                                                                 expectedLength: 16)
        let phone = Curve25519.KeyAgreement.PrivateKey()
        let phonePublicKey = phone.publicKey.rawRepresentation
        let transcript = NativeDeviceLinkCrypto.transcript(mode: "qr", origin: origin,
            accountBinding: accountBinding, offerId: offerID, deviceKey: devicePublicKey,
            phoneKey: phonePublicKey)
        let root = try NativeDeviceLinkCrypto.root(identity: phone, phoneKey: devicePublicKey,
                                                   transcript: transcript, qrSecret: secret)
        let mac = NativeDeviceLinkCrypto.proof(root: root, transcript: transcript, role: "qr-phone-confirmation")
        let body = ["type": "qr-phone-proof", "offerId": offerID,
                    "phonePublicKey": NativeDeviceLinkCrypto.base64url(phonePublicKey),
                    "mac": NativeDeviceLinkCrypto.base64url(mac)]
        return try NativeDeviceLinkCrypto.base64url(JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
    }

    private func makeHost(relay: PairingStateRelay, clock: PairingStateClock,
                          storage: PairingStateStorage = PairingStateStorage()) throws -> NativeDeviceLinkHost {
        let host = NativeDeviceLinkHost(storage: storage, now: { clock.now },
            sleep: { try await clock.sleep($0) })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        return host
    }

    private func waitUntil(_ description: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(description)")
        throw PairingStateFailure.timeout
    }
}

private enum PairingStateFailure: Error { case timeout }

private extension NativeDeviceLinkHost.PairingState {
    var isOffer: Bool {
        if case .offer = self { return true }
        return false
    }
}

@MainActor
private final class PairingStateClock {
    private(set) var now = Int64(Date().timeIntervalSince1970 * 1_000)

    func advance(milliseconds: Int64) { now += milliseconds }

    func sleep(_ duration: Duration) async throws {
        let target = now + Int64(duration.components.seconds) * 1_000
            + Int64(duration.components.attoseconds / 1_000_000_000_000_000)
        while now < target { try await Task.sleep(for: .milliseconds(10)) }
    }
}

private final class PairingStateStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    init() {}

    init(seededFor binding: NativeDeviceLinkBinding, now: Int64,
         localOffer: String? = nil, otherOffer: String? = nil, savedLink: String) throws {
        let material = PairingStateSavedLink.material(for: savedLink, binding: binding)
        var offers: [String: PairingStateIssuedOffer] = [:]
        if let localOffer {
            offers[localOffer] = .init(account: binding.accountBinding, origin: binding.issuer.rawValue,
                                       session: binding.sessionID, expiresAt: now + 300_000)
        }
        if let otherOffer {
            offers[otherOffer] = .init(account: binding.accountBinding, origin: binding.issuer.rawValue,
                                       session: UUID(), expiresAt: now + 300_000)
        }
        let state = PairingStateSavedState(identity: NativeDeviceLinkPairing.newIdentity(),
            links: [savedLink: .init(material: material, session: binding.sessionID)],
            issuedOffers: offers)
        data = try JSONEncoder().encode(state)
    }

    func snapshot() throws -> PairingStateSavedState {
        try JSONDecoder().decode(PairingStateSavedState.self, from: XCTUnwrap(load()))
    }

    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}

private struct PairingStateSavedState: Codable {
    let identity: Data
    let enabled = true
    let ceiling = NativeDeviceLinkMode.askForApproval
    let projects: Set<String> = []
    let links: [String: PairingStateSavedLink]
    let revocations: [String] = []
    let approvals: [String] = []
    let issuedOffers: [String: PairingStateIssuedOffer]?
}

private struct PairingStateIssuedOffer: Codable {
    let account: String
    let origin: String
    let session: UUID
    let expiresAt: Int64
}

private struct PairingStateSavedLink: Codable {
    let material: NativeDeviceLinkMaterial
    let session: UUID
    let date = Date()
    let name = "Saved phone"
    let confirmed = true
    let proofSent = false
    let sendCounter: UInt64 = 1
    let receiveCounter: UInt64 = 1
    let receivedDigests: [Data] = []
    let outbox: [String] = []
    let admittedRuns: Set<String> = []
    let threads: [String: UUID] = [:]

    static func material(for linkID: String, binding: NativeDeviceLinkBinding) -> NativeDeviceLinkMaterial {
        .init(origin: binding.issuer.description, accountBinding: binding.accountBinding, linkId: linkID,
              localPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 81, count: 32)),
              peerPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 82, count: 32)),
              sendKey: Data(repeating: 83, count: 32), receiveKey: Data(repeating: 84, count: 32))
    }
}

@MainActor
private final class PairingStateRelay: NativeDeviceLinkRelaying {
    nonisolated let binding: NativeDeviceLinkBinding
    private let clock: PairingStateClock
    private let offerID = NativeDeviceLinkCrypto.base64url(Data(repeating: 77, count: 24))
    var offerResults: [Result<NativeDeviceLinkOffer, NativeDeviceLinkRelayError>] = []
    var holdOffers = false
    var listedLinks: [String] = []
    var requireAttachmentForRevocation = false
    private(set) var signingKey: Data?
    private(set) var receiveCount = 0
    private(set) var offerCount = 0
    private(set) var revoked: [String] = []
    private(set) var sentLinks: [String] = []
    private var eventHandler: (@Sendable (NativeDeviceLinkEvent) async throws -> Void)?

    init(clock: PairingStateClock, binding suppliedBinding: NativeDeviceLinkBinding? = nil) throws {
        self.clock = clock
        let issuer = try NativeIssuer("https://fixture.example.test")
        binding = suppliedBinding ?? .init(issuer: issuer, sessionID: UUID(),
            accountBinding: NativeDeviceLinkCrypto.accountBinding(issuer: issuer.description,
                ownerID: "pairing-state-fixture"))
    }

    func makeOffer() -> NativeDeviceLinkOffer {
        .init(linkID: offerID, accountBinding: binding.accountBinding,
              expiresAt: Date(timeIntervalSince1970: Double(clock.now + 300_000) / 1_000))
    }

    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        receiveCount += 1
        eventHandler = event
        try await event(.ready)
        while !Task.isCancelled { try await Task.sleep(for: .milliseconds(20)) }
    }

    func emitPhone(_ frame: String, linkID: String) async throws {
        try await eventHandler?(.frame(id: UUID().uuidString, linkID: linkID, frame: frame))
    }

    func offer() async throws -> NativeDeviceLinkOffer {
        offerCount += 1
        while holdOffers { try await Task.sleep(for: .milliseconds(20)) }
        guard !offerResults.isEmpty else { throw NativeDeviceLinkRelayError.invalidResponse }
        return try offerResults.removeFirst().get()
    }

    func links() async throws -> [NativeDeviceLinkRelayLink] {
        listedLinks.map { .init(linkID: $0, createdAt: Date()) }
    }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {
        signingKey = identity.publicKey.rawRepresentation
    }
    func send(linkID: String, frame: String) async throws { sentLinks.append(linkID) }
    func confirm(linkID: String) async throws -> Bool { false }
    func acknowledge(id: String) async throws {}
    func revoke(linkID: String) async throws {
        if requireAttachmentForRevocation, signingKey == nil {
            throw NativeDeviceLinkRelayError.http(status: 404, code: nil)
        }
        revoked.append(linkID)
        listedLinks.removeAll { $0 == linkID }
    }
}
