import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkPairAgainTests: XCTestCase {
    private static let testOrigin = "https://fusion-id-test.example.test"

    private func makeBinding(sessionID: UUID = UUID()) throws -> NativeDeviceLinkBinding {
        let issuer = try NativeIssuer(Self.testOrigin)
        let digest = Data(SHA256.hash(data: Data("id-test-owner".utf8)))
        return NativeDeviceLinkBinding(
            issuer: issuer,
            sessionID: sessionID,
            accountBinding: "fdla1_" + NativeDeviceLinkCrypto.base64url(digest)
        )
    }

    private func makeOfferID() -> String {
        NativeDeviceLinkCrypto.base64url(Data((0..<24).map { _ in UInt8.random(in: 0...255) }))
    }

    private func makeIdentityKey() -> (key: Curve25519.KeyAgreement.PrivateKey, text: String, bytes: Data) {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let bytes = key.publicKey.rawRepresentation
        return (key, NativeDeviceLinkCrypto.base64url(bytes), bytes)
    }

    private func encodeJSON(_ object: [String: Any]) throws -> String {
        try NativeDeviceLinkCrypto.base64url(JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))
    }

    private func makeQRProofFrame(
        qrText: String,
        accountBinding: String,
        ephemeral: Curve25519.KeyAgreement.PrivateKey,
        transcriptIdentity: Data?,
        identityPrivateForProof: Curve25519.KeyAgreement.PrivateKey? = nil,
        wireIdentity: Any?
    ) throws -> String {
        let qr = try JSONSerialization.jsonObject(with: Data(qrText.utf8)) as! [String: Any]
        let origin = qr["origin"] as! String
        let offerID = qr["offerId"] as! String
        let devicePub = try NativeDeviceLinkCrypto.decodeBase64url(qr["devicePublicKey"] as! String, expectedLength: 32)
        let secret = try NativeDeviceLinkCrypto.decodeBase64url(qr["secret"] as! String, expectedLength: 16)
        let phonePub = ephemeral.publicKey.rawRepresentation
        let tx = NativeDeviceLinkCrypto.transcript(
            mode: "qr", origin: origin, accountBinding: accountBinding, offerId: offerID,
            deviceKey: devicePub, phoneKey: phonePub, phoneIdentity: transcriptIdentity
        )
        let identityShared = try identityPrivateForProof.map {
            try NativeDeviceLinkCrypto.identitySharedSecret(identity: $0, peerKey: devicePub)
        }
        let root = try NativeDeviceLinkCrypto.root(identity: ephemeral, phoneKey: devicePub, transcript: tx,
                                                   qrSecret: secret, identityShared: identityShared)
        let mac = NativeDeviceLinkCrypto.proof(root: root, transcript: tx, role: "qr-phone-confirmation")
        var payload: [String: Any] = [
            "type": "qr-phone-proof",
            "offerId": offerID,
            "phonePublicKey": NativeDeviceLinkCrypto.base64url(phonePub),
            "mac": NativeDeviceLinkCrypto.base64url(mac),
        ]
        if let wireIdentity { payload["phoneIdentity"] = wireIdentity }
        return try encodeJSON(payload)
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2.5,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for: \(description)", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func prepared(quarantined: Bool = true, ready: Bool = true, suppression: UserDefaults? = nil) async throws -> (NativeDeviceLinkHost, PairAgainRelay, PairAgainMemoryStorage, PairAgainClock, String, UUID) {
        let binding = try makeBinding()
        let storage = PairAgainMemoryStorage()
        let clock = PairAgainClock(ms: 1_760_000_000_000)
        let initialRelay = PairAgainRelay(binding: binding)
        let initial = NativeDeviceLinkHost(storage: storage, now: { clock.ms })
        try initial.useFixture(relay: initialRelay, projects: { [] }, start: { _, _ in fatalError("unused") })
        initialRelay.emit(.ready)
        let oldID = makeOfferID()
        try await start(initial, initialRelay, clock, id: oldID)
        try await finish(initial, initialRelay, id: oldID)
        initial.renamePhone(oldID, name: "Daily phone")
        initial.disconnectFixture()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(storage.load())) as? [String: Any])
        var links = try XCTUnwrap(json["links"] as? [String: [String: Any]])
        let thread = UUID()
        links[oldID]?["quarantined"] = quarantined
        links[oldID]?["threads"] = ["project:chat": thread.uuidString]
        json["links"] = links
        try storage.save(JSONSerialization.data(withJSONObject: json))
        let relay = PairAgainRelay(binding: binding)
        let host = NativeDeviceLinkHost(storage: storage, localSuppression: suppression, now: { clock.ms })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        if ready { relay.emit(.ready) }
        return (host, relay, storage, clock, oldID, thread)
    }

    private func start(_ host: NativeDeviceLinkHost, _ relay: PairAgainRelay, _ clock: PairAgainClock,
                       id: String, replacing: String? = nil) async throws {
        relay.nextOffer = .init(linkID: id, accountBinding: relay.binding.accountBinding,
                               expiresAt: Date(timeIntervalSince1970: Double(clock.ms + 180_000) / 1_000))
        if let replacing { XCTAssertTrue(host.beginPairing(replacing: replacing)) }
        else { host.beginPairing() }
        try await waitUntil("offer") { if case .offer(let p) = host.pairingState { p.id == id } else { false } }
    }

    private func finish(_ host: NativeDeviceLinkHost, _ relay: PairAgainRelay, id: String,
                        identity: Curve25519.KeyAgreement.PrivateKey? = nil, waiting: Bool = false) async throws {
        let qr = try XCTUnwrap(host.pairing?.qrPayload)
        let bytes = identity?.publicKey.rawRepresentation
        let frame = try makeQRProofFrame(qrText: qr, accountBinding: relay.binding.accountBinding,
                                        ephemeral: .init(), transcriptIdentity: bytes,
                                        identityPrivateForProof: identity,
                                        wireIdentity: bytes.map(NativeDeviceLinkCrypto.base64url))
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: id, frame: frame))
        try await waitUntil("pair result") {
            waiting ? relay.confirmCalls.contains(id) : host.pairingState == .linked
        }
    }

    func testLegacyAndIdentityReplaceOneRowPreservingNameMappingAndOrderDate() async throws {
        for identity: Curve25519.KeyAgreement.PrivateKey? in [nil, .init()] {
            let (host, relay, storage, clock, oldID, thread) = try await prepared()
            defer { host.disconnectFixture() }
            let oldDate = try XCTUnwrap(host.phones.first?.linkedAt)
            XCTAssertTrue(host.canPairAgain(oldID))
            let newID = makeOfferID()
            try await start(host, relay, clock, id: newID, replacing: oldID)
            XCTAssertEqual(host.phones.map(\.id), [oldID])
            try await finish(host, relay, id: newID, identity: identity)
            XCTAssertEqual(host.phones.map(\.id), [newID])
            XCTAssertEqual(host.phones.first?.name, "Daily phone")
            XCTAssertEqual(host.phones.first?.linkedAt, oldDate)
            XCTAssertEqual(host.relinkNotice, "Same phone, re-linked")
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(storage.load())) as? [String: Any])
            let links = try XCTUnwrap(json["links"] as? [String: [String: Any]])
            XCTAssertEqual((links[newID]?["threads"] as? [String: String])?["project:chat"], thread.uuidString)
            XCTAssertNil(links[oldID])
            try await waitUntil("old revocation") { relay.revoked.contains(oldID) }
        }
    }

    func testCancelAfterProofAndLateLinkedKeepsOldRow() async throws {
        let (host, relay, _, clock, oldID, _) = try await prepared()
        defer { host.disconnectFixture() }
        relay.confirms = false
        let newID = makeOfferID()
        try await start(host, relay, clock, id: newID, replacing: oldID)
        try await finish(host, relay, id: newID, waiting: true)
        host.cancelPairing()
        relay.emit(.linked(id: UUID().uuidString.lowercased(), linkID: newID))
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(host.phones.map(\.id), [oldID])
        XCTAssertEqual(host.phones.first?.name, "Daily phone")
        XCTAssertFalse(relay.revoked.contains(oldID))
        XCTAssertNil(host.relinkNotice)
    }

    func testSheetRestartPreservesTargetAndGenericStartClearsIt() async throws {
        let (host, relay, _, clock, oldID, _) = try await prepared()
        defer { host.disconnectFixture() }
        try await start(host, relay, clock, id: makeOfferID(), replacing: oldID)
        let restartedID = makeOfferID()
        relay.nextOffer = .init(linkID: restartedID, accountBinding: relay.binding.accountBinding,
                               expiresAt: Date(timeIntervalSince1970: Double(clock.ms + 180_000) / 1_000))
        host.restartPairing()
        try await waitUntil("restart") { host.pairing?.id == restartedID }
        try await finish(host, relay, id: restartedID)
        XCTAssertEqual(host.phones.map(\.id), [restartedID])
        let genericID = makeOfferID()
        try await start(host, relay, clock, id: genericID)
        try await finish(host, relay, id: genericID)
        XCTAssertEqual(host.phones.count, 2)
    }

    func testPersistedProvisionalReplacementFinishesAfterRestart() async throws {
        let (host, relay, storage, clock, oldID, _) = try await prepared()
        relay.confirms = false
        let newID = makeOfferID()
        try await start(host, relay, clock, id: newID, replacing: oldID)
        try await finish(host, relay, id: newID, waiting: true)
        let saved = try XCTUnwrap(storage.load())
        host.disconnectFixture()
        let restoredStorage = PairAgainMemoryStorage()
        try restoredStorage.save(saved)
        let restoredRelay = PairAgainRelay(binding: relay.binding)
        let restored = NativeDeviceLinkHost(storage: restoredStorage, now: { clock.ms })
        defer { restored.disconnectFixture() }
        try restored.useFixture(relay: restoredRelay, projects: { [] }, start: { _, _ in fatalError("unused") })
        restoredRelay.emit(.ready)
        try await waitUntil("restart confirms target") { restored.phones.map(\.id) == [newID] }
        XCTAssertEqual(restored.phones.first?.name, "Daily phone")
        try await waitUntil("restart revokes target") { restoredRelay.revoked.contains(oldID) }
    }

    func testExplicitPairCannotMergeAnotherConfirmedIdentityRow() async throws {
        let (host, relay, _, clock, oldID, _) = try await prepared()
        defer { host.disconnectFixture() }
        let otherID = makeOfferID()
        let identity = Curve25519.KeyAgreement.PrivateKey()
        try await start(host, relay, clock, id: otherID)
        try await finish(host, relay, id: otherID, identity: identity)
        let newID = makeOfferID()
        try await start(host, relay, clock, id: newID, replacing: oldID)
        try await finish(host, relay, id: newID, identity: identity, waiting: true)
        try await waitUntil("conflict rejected") { host.pairingState == .failed(.verification) }
        XCTAssertEqual(Set(host.phones.map(\.id)), Set([oldID, otherID]))
        XCTAssertFalse(relay.revoked.contains(oldID))
        XCTAssertFalse(relay.revoked.contains(otherID))
    }

    func testOfflineEligibilityRequiresMoreThanOneDay() async throws {
        let (host, _, _, clock, oldID, _) = try await prepared(quarantined: false, ready: false)
        defer { host.disconnectFixture() }
        XCTAssertEqual(host.phones.first?.connectionStatus, .offline)
        XCTAssertFalse(host.canPairAgain(oldID))
        clock.ms += 86_400_000
        XCTAssertFalse(host.canPairAgain(oldID))
        clock.ms += 1
        XCTAssertTrue(host.canPairAgain(oldID))
    }

    func testRemovedTargetCannotBeRecreatedByLateConfirmation() async throws {
        let (host, relay, _, clock, oldID, _) = try await prepared()
        defer { host.disconnectFixture() }
        relay.confirms = false
        let newID = makeOfferID()
        try await start(host, relay, clock, id: newID, replacing: oldID)
        try await finish(host, relay, id: newID, waiting: true)
        host.forgetPhone(oldID)
        relay.emit(.linked(id: UUID().uuidString.lowercased(), linkID: newID))
        try await waitUntil("removed target rejected") { host.pairingState == .failed(.verification) }
        XCTAssertTrue(host.phones.isEmpty)
    }

    private enum CancellationCase { case failedCancelWrite, optOut, failedConfirmationWrite }

    private func verifyCancellationRecovery(_ scenario: CancellationCase) async throws {
        let suite = "FusionPairAgainCancellationTests-" + UUID().uuidString
        let suppression = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { suppression.removePersistentDomain(forName: suite) }
        let (host, relay, storage, clock, oldID, thread) = try await prepared(suppression: suppression)
        relay.confirms = false
        let newID = makeOfferID()
        try await start(host, relay, clock, id: newID, replacing: oldID)
        try await finish(host, relay, id: newID, waiting: true)
        let before = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(storage.load())) as? [String: Any])
        let oldMaterial = (before["links"] as? [String: [String: Any]])?[oldID]?["material"] as? NSDictionary
        switch scenario {
        case .failedCancelWrite:
            storage.failWrites = true
            host.cancelPairing()
        case .optOut:
            host.setEnabled(false)
        case .failedConfirmationWrite:
            storage.failWrites = true
            relay.emit(.linked(id: UUID().uuidString.lowercased(), linkID: newID))
            try await waitUntil("failed confirmation storage write") { !host.isEnabled }
        }
        XCTAssertFalse(relay.revoked.contains(oldID))
        storage.failWrites = false
        let restoredRelay = PairAgainRelay(binding: relay.binding)
        let restored = NativeDeviceLinkHost(storage: storage, localSuppression: suppression, now: { clock.ms })
        defer { restored.disconnectFixture() }
        try restored.useFixture(relay: restoredRelay, projects: { [] }, start: { _, _ in fatalError("unused") })
        restoredRelay.emit(.ready)
        // Even an already-confirmed relay delivery cannot override the durable denial.
        restoredRelay.emit(.linked(id: UUID().uuidString.lowercased(), linkID: newID))
        try await waitUntil("cancelled provisional revoked after re-enable") { restoredRelay.revoked.contains(newID) }
        XCTAssertEqual(restored.phones.map(\.id), [oldID])
        XCTAssertEqual(restored.phones.first?.name, "Daily phone")
        XCTAssertFalse(restoredRelay.revoked.contains(oldID))
        XCTAssertFalse(restoredRelay.confirmCalls.contains(newID))
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(storage.load())) as? [String: Any])
        let links = try XCTUnwrap(after["links"] as? [String: [String: Any]])
        XCTAssertEqual(links[oldID]?["material"] as? NSDictionary, oldMaterial)
        XCTAssertEqual((links[oldID]?["threads"] as? [String: String])?["project:chat"], thread.uuidString)
        XCTAssertNil(links[newID])
    }

    func testCancelSurvivesProtectedStorageWriteFailureAndRestart() async throws {
        try await verifyCancellationRecovery(.failedCancelWrite)
    }

    func testOptOutCancelsExplicitReplacementBeforeReenable() async throws {
        try await verifyCancellationRecovery(.optOut)
    }

    func testFailedConfirmationTransactionCannotResumeReplacementOnRestart() async throws {
        try await verifyCancellationRecovery(.failedConfirmationWrite)
    }

    func testMissingTargetAndLostAuthorizationCannotStartReplacement() async throws {
        let (host, _, _, _, oldID, _) = try await prepared()
        XCTAssertFalse(host.beginPairing(replacing: "missing"))
        host.disconnectFixture()
        XCTAssertFalse(host.canPairAgain(oldID))
        XCTAssertFalse(host.beginPairing(replacing: oldID))
    }
}

private final class PairAgainClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64
    init(ms: Int64) { value = ms }
    var ms: Int64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class PairAgainMemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    var failWrites = false
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func replace(_ data: Data, expected: Data?) throws {
        try lock.withLock {
            if failWrites { throw CocoaError(.fileWriteUnknown) }
            self.data = data
        }
    }
    func delete() throws { lock.withLock { data = nil } }
}

private final class PairAgainRelay: NativeDeviceLinkRelaying, @unchecked Sendable {
    let binding: NativeDeviceLinkBinding
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<NativeDeviceLinkEvent, any Error>.Continuation?
    private var queued: [NativeDeviceLinkEvent] = []

    var confirms = true
    var confirmCalls: [String] = []
    var nextOffer: NativeDeviceLinkOffer?
    var sentFrames: [(linkID: String, frame: String)] = []
    var revoked: [String] = []

    init(binding: NativeDeviceLinkBinding) { self.binding = binding }

    func emit(_ event: NativeDeviceLinkEvent) {
        lock.withLock {
            if let continuation { continuation.yield(event) }
            else { queued.append(event) }
        }
    }

    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        let stream = AsyncThrowingStream<NativeDeviceLinkEvent, any Error> { cont in
            lock.withLock {
                continuation = cont
                for item in queued { cont.yield(item) }
                queued.removeAll()
            }
        }
        for try await item in stream { try await event(item) }
    }

    func offer() async throws -> NativeDeviceLinkOffer {
        guard let nextOffer else { throw NativeDeviceLinkRelayError.invalidResponse }
        return nextOffer
    }
    func links() async throws -> [NativeDeviceLinkRelayLink] { [] }
    func send(linkID: String, frame: String) async throws { sentFrames.append((linkID, frame)) }
    func confirm(linkID: String) async throws -> Bool { confirmCalls.append(linkID); return confirms }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {}
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws {}
    func acknowledge(id: String) async throws {}
    func revoke(linkID: String) async throws { revoked.append(linkID) }
}
