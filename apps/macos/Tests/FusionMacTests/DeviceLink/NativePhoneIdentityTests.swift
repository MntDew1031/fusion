import AppKit
import CryptoKit
import Foundation
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativePhoneIdentityTests: XCTestCase {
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

    // MARK: - 1. QR re-pair with same stable identity (different ephemeral keys)

    func testQRPairsTwiceWithSameIdentityMergesAndShowsRelinkNotice() async throws {
        let binding = try makeBinding()
        let offer1 = makeOfferID()
        let offer2 = makeOfferID()
        let clock = IdentityClock(ms: 1_760_000_000_000)
        let storage = IdentityMemoryStorage()
        let relay = IdentityMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(
            storage: storage,
            now: { clock.ms },
            sleep: { _ in try await Task.sleep(for: .milliseconds(80)) }
        )
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(30))

        let stable = makeIdentityKey()

        func pairQR(offerID: String, ephemeral: Curve25519.KeyAgreement.PrivateKey) async throws {
            let expires = Date(timeIntervalSince1970: Double(clock.ms) / 1_000 + 180)
            relay.nextOffer = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expires)
            host.beginPairing()
            try await waitUntil("offer \(offerID)") {
                if case .offer(let p) = host.pairingState { return p.id == offerID }
                return false
            }
            guard case .offer(let p) = host.pairingState, let qrText = p.qrPayload else {
                return XCTFail("Missing QR payload")
            }
            let frame = try makeQRProofFrame(qrText: qrText, accountBinding: binding.accountBinding,
                                             ephemeral: ephemeral, transcriptIdentity: stable.bytes,
                                             identityPrivateForProof: stable.key, wireIdentity: stable.text)
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: frame))
            try await waitUntil("linked \(offerID)") { host.pairingState == .linked }
        }

        try await pairQR(offerID: offer1, ephemeral: .init())
        XCTAssertEqual(host.phones.map(\.id), [offer1])
        XCTAssertNil(host.relinkNotice)
        host.renamePhone(offer1, name: "example iPhone")

        clock.ms += 60_000
        try await pairQR(offerID: offer2, ephemeral: .init())

        XCTAssertEqual(host.phones.count, 1)
        XCTAssertEqual(host.phones.first?.id, offer2)
        XCTAssertEqual(host.phones.first?.name, "example iPhone")
        XCTAssertEqual(host.phones.first?.displayName, "example iPhone")
        XCTAssertEqual(host.relinkNotice, "Same phone, re-linked")
        try await waitUntil("old offer revoked") { relay.revoked.contains(offer1) }

        let storedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(try storage.load())) as? [String: Any])
        let storedLinks = try XCTUnwrap(storedJSON["links"] as? [String: [String: Any]])
        XCTAssertEqual(Array(storedLinks.keys), [offer2])
        let material = try XCTUnwrap(storedLinks[offer2]?["material"] as? [String: Any])
        XCTAssertEqual(material["peerIdentity"] as? String, stable.text)

        // Notice clears automatically after bounded delay.
        try await waitUntil("relinkNotice auto-clears") { host.relinkNotice == nil }
    }

    // MARK: - 2. Typed re-pair with same stable identity

    func testTypedPairsTwiceWithSameIdentityMerges() async throws {
        let binding = try makeBinding()
        let offer1 = makeOfferID()
        let offer2 = makeOfferID()
        let clock = IdentityClock(ms: 1_760_000_000_000)
        let relay = IdentityMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(
            storage: IdentityMemoryStorage(),
            now: { clock.ms },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(30))

        let stable = makeIdentityKey()

        func pairTyped(offerID: String) async throws {
            let expires = Date(timeIntervalSince1970: Double(clock.ms) / 1_000 + 180)
            relay.nextOffer = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expires)
            relay.sentFrames.removeAll()
            host.beginPairing()
            try await waitUntil("offer \(offerID)") {
                if case .offer(let p) = host.pairingState { return p.id == offerID }
                return false
            }
            guard case .offer(let p) = host.pairingState, let code = p.code else { return XCTFail("Missing code") }
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let phonePub = ephemeral.publicKey.rawRepresentation
            let phoneNonce = try NativeDeviceLinkCrypto.randomBytes(count: 32)
            let commitment = NativeDeviceLinkCrypto.typedCommitment(
                origin: Self.testOrigin, accountBinding: binding.accountBinding, offerId: offerID,
                phoneKey: phonePub, phoneNonce: phoneNonce, phoneIdentity: stable.bytes
            )
            let commitFrame = try encodeJSON([
                "type": "typed-commit", "offerId": offerID,
                "commitment": NativeDeviceLinkCrypto.base64url(commitment),
            ])
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: commitFrame))
            try await waitUntil("frozen key sent") { relay.sentFrames.count == 1 }
            let frozenData = try NativeDeviceLinkCrypto.decodeBase64url(relay.sentFrames[0].frame)
            let frozen = try JSONSerialization.jsonObject(with: frozenData) as! [String: String]
            let devicePub = try NativeDeviceLinkCrypto.decodeBase64url(frozen["devicePublicKey"]!, expectedLength: 32)
            let deviceNonce = try NativeDeviceLinkCrypto.decodeBase64url(frozen["deviceNonce"]!, expectedLength: 32)

            let revealFrame = try encodeJSON([
                "type": "typed-reveal", "offerId": offerID,
                "phonePublicKey": NativeDeviceLinkCrypto.base64url(phonePub),
                "nonce": NativeDeviceLinkCrypto.base64url(phoneNonce),
                "phoneIdentity": stable.text,
            ])
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: revealFrame))
            try await waitUntil("comparing \(offerID)") {
                if case .comparing(let c) = host.pairingState { return c.id == offerID }
                return false
            }
            let tx = NativeDeviceLinkCrypto.transcript(
                mode: "typed", origin: Self.testOrigin, accountBinding: binding.accountBinding, offerId: offerID,
                deviceKey: devicePub, phoneKey: phonePub,
                typedFields: [phoneNonce, commitment, deviceNonce], phoneIdentity: stable.bytes
            )
            guard case .comparing(let c) = host.pairingState else { return }
            XCTAssertEqual(c.words, NativeDeviceLinkCrypto.comparisonWords(tx))

            let identityShared = try NativeDeviceLinkCrypto.identitySharedSecret(identity: stable.key, peerKey: devicePub)
            let root = try NativeDeviceLinkCrypto.root(identity: ephemeral, phoneKey: devicePub, transcript: tx,
                                                       qrSecret: nil, identityShared: identityShared)
            let key = NativeDeviceLinkCrypto.key(root: root, transcript: tx, role: "typed-phone-approval-aead")
            let aad = NativeDeviceLinkCrypto.framed([NativeDeviceLinkCrypto.domain, "typed-phone-approval"].map(NativeDeviceLinkCrypto.utf8) + [tx])
            let sealed = try ChaChaPoly.seal(Data(code.utf8), using: key, authenticating: aad)
            let approvalFrame = try encodeJSON([
                "type": "typed-phone-approval", "offerId": offerID,
                "nonce": NativeDeviceLinkCrypto.base64url(Data(sealed.nonce)),
                "ciphertext": NativeDeviceLinkCrypto.base64url(sealed.ciphertext),
                "tag": NativeDeviceLinkCrypto.base64url(sealed.tag),
            ])
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: approvalFrame))
            host.confirmWords(true)
            try await waitUntil("linked \(offerID)") { host.pairingState == .linked }
        }

        try await pairTyped(offerID: offer1)
        host.renamePhone(offer1, name: "Daily iPhone")
        clock.ms += 60_000
        try await pairTyped(offerID: offer2)
        XCTAssertEqual(host.phones.count, 1)
        XCTAssertEqual(host.phones.first?.id, offer2)
        XCTAssertEqual(host.phones.first?.name, "Daily iPhone")
        XCTAssertEqual(host.relinkNotice, "Same phone, re-linked")
        try await waitUntil("old typed offer revoked") { relay.revoked.contains(offer1) }
    }

    // MARK: - 3. Legacy phone with no identity keeps two rows with "(2)"

    func testPairsTwiceWithNoIdentityKeepsTwoRowsWithSuffix() async throws {
        let binding = try makeBinding()
        let offer1 = makeOfferID()
        let offer2 = makeOfferID()
        let clock = IdentityClock(ms: 1_760_000_000_000)
        let relay = IdentityMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(storage: IdentityMemoryStorage(), now: { clock.ms })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(30))

        for offerID in [offer1, offer2] {
            let expires = Date(timeIntervalSince1970: Double(clock.ms) / 1_000 + 180)
            relay.nextOffer = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expires)
            host.beginPairing()
            try await waitUntil("offer \(offerID)") {
                if case .offer(let p) = host.pairingState { return p.id == offerID }
                return false
            }
            guard case .offer(let p) = host.pairingState, let qrText = p.qrPayload else { return XCTFail() }
            let frame = try makeQRProofFrame(qrText: qrText, accountBinding: binding.accountBinding,
                                             ephemeral: .init(), transcriptIdentity: nil, wireIdentity: nil)
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: frame))
            try await waitUntil("linked \(offerID)") { host.pairingState == .linked }
            clock.ms += 10_000
        }

        XCTAssertEqual(host.phones.count, 2)
        XCTAssertEqual(host.phones.map(\.displayName), ["Phone", "Phone (2)"])
        XCTAssertNil(host.relinkNotice)
    }

    // MARK: - 4. Mismatched, unbound, or malformed identity rejected with plain error

    func testMismatchedUnboundOrMalformedIdentityRejected() async throws {
        let binding = try makeBinding()
        let idA = makeIdentityKey()
        let idB = makeIdentityKey()
        let nowMS: Int64 = 1_760_000_000_000
        let expires = Date(timeIntervalSince1970: Double(nowMS) / 1_000 + 180)

        let cases: [(String, Data?, Any?)] = [
            ("unbound injected identity", nil, idB.text),
            ("swapped identity", idA.bytes, idB.text),
            ("malformed short identity", nil, "AAAA"),
            ("malformed non-string identity", nil, 12345),
        ]

        for (label, txID, wireID) in cases {
            let relay = IdentityMockRelay(binding: binding)
            let host = NativeDeviceLinkHost(storage: IdentityMemoryStorage(), now: { nowMS })
            try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
            relay.emit(.ready)
            try await Task.sleep(for: .milliseconds(25))

            let offerID = makeOfferID()
            relay.nextOffer = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expires)
            host.beginPairing()
            try await waitUntil("offer for \(label)") {
                if case .offer(let p) = host.pairingState { return p.id == offerID }
                return false
            }
            guard case .offer(let p) = host.pairingState, let qrText = p.qrPayload else { return XCTFail() }
            let frame = try makeQRProofFrame(qrText: qrText, accountBinding: binding.accountBinding,
                                             ephemeral: .init(), transcriptIdentity: txID, wireIdentity: wireID)
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: frame))
            try await waitUntil("rejected \(label)") {
                host.pairingState == .failed(.verification)
            }
            XCTAssertEqual(NativeDeviceLinkHost.PairingFailure.verification.message, "Pairing could not be verified.")
            XCTAssertTrue(host.phones.isEmpty, label)
        }

        // Stripped identity (bound in transcript, omitted on wire) rejected at crypto layer.
        let pairing = try NativeDeviceLinkPairing(identity: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        let offerID = makeOfferID()
        let display = try pairing.begin(origin: Self.testOrigin, accountBinding: binding.accountBinding,
                                        offerId: offerID, expiresAt: nowMS + 180_000, now: nowMS)
        let stripped = try makeQRProofFrame(qrText: display.qrPayload, accountBinding: binding.accountBinding,
                                            ephemeral: .init(), transcriptIdentity: idA.bytes,
                                            identityPrivateForProof: idA.key, wireIdentity: nil)
        XCTAssertThrowsError(try pairing.receive(stripped, offerId: offerID, now: nowMS))

        // Typed swapped identity rejected with invalidIdentity -> .failed(.verification).
        let relay = IdentityMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(storage: IdentityMemoryStorage(), now: { nowMS })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(25))
        let typedOffer = makeOfferID()
        relay.nextOffer = NativeDeviceLinkOffer(linkID: typedOffer, accountBinding: binding.accountBinding, expiresAt: expires)
        host.beginPairing()
        try await waitUntil("typed offer") {
            if case .offer(let p) = host.pairingState { return p.id == typedOffer }
            return false
        }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let nonce = try NativeDeviceLinkCrypto.randomBytes(count: 32)
        let commit = NativeDeviceLinkCrypto.typedCommitment(
            origin: Self.testOrigin, accountBinding: binding.accountBinding, offerId: typedOffer,
            phoneKey: ephemeral.publicKey.rawRepresentation, phoneNonce: nonce, phoneIdentity: idA.bytes
        )
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: typedOffer, frame: try encodeJSON([
            "type": "typed-commit", "offerId": typedOffer, "commitment": NativeDeviceLinkCrypto.base64url(commit),
        ])))
        try await waitUntil("frozen sent") { relay.sentFrames.count == 1 }
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: typedOffer, frame: try encodeJSON([
            "type": "typed-reveal", "offerId": typedOffer,
            "phonePublicKey": NativeDeviceLinkCrypto.base64url(ephemeral.publicKey.rawRepresentation),
            "nonce": NativeDeviceLinkCrypto.base64url(nonce),
            "phoneIdentity": idB.text,
        ])))
        try await waitUntil("typed mismatch rejected") { host.pairingState == .failed(.verification) }
        XCTAssertTrue(host.phones.isEmpty)
    }

    // MARK: - 5. Legacy key reuse merges into new stable identity & launch cleanup

    func testLegacyReusedKeyMergesWithStableIdentity() async throws {
        let binding = try makeBinding()
        let offer1 = makeOfferID()
        let offer2 = makeOfferID()
        let nowMS: Int64 = 1_760_000_000_000
        let expires = Date(timeIntervalSince1970: Double(nowMS) / 1_000 + 180)
        let relay = IdentityMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(storage: IdentityMemoryStorage(), now: { nowMS })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(25))

        let stable = makeIdentityKey()

        // Pairing 1: legacy (no phoneIdentity), reusing stable.key as phonePublicKey.
        relay.nextOffer = NativeDeviceLinkOffer(linkID: offer1, accountBinding: binding.accountBinding, expiresAt: expires)
        host.beginPairing()
        try await waitUntil("offer1") { if case .offer(let p) = host.pairingState { p.id == offer1 } else { false } }
        guard case .offer(let p1) = host.pairingState, let qr1 = p1.qrPayload else { return XCTFail() }
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offer1, frame: try makeQRProofFrame(
            qrText: qr1, accountBinding: binding.accountBinding, ephemeral: stable.key, transcriptIdentity: nil, wireIdentity: nil
        )))
        try await waitUntil("linked1") { host.pairingState == .linked }

        // Pairing 2: upgraded (ephemeral phonePublicKey + phoneIdentity = stable).
        relay.nextOffer = NativeDeviceLinkOffer(linkID: offer2, accountBinding: binding.accountBinding, expiresAt: expires)
        host.beginPairing()
        try await waitUntil("offer2") { if case .offer(let p) = host.pairingState { p.id == offer2 } else { false } }
        guard case .offer(let p2) = host.pairingState, let qr2 = p2.qrPayload else { return XCTFail() }
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offer2, frame: try makeQRProofFrame(
            qrText: qr2, accountBinding: binding.accountBinding, ephemeral: .init(), transcriptIdentity: stable.bytes,
            identityPrivateForProof: stable.key, wireIdentity: stable.text
        )))
        try await waitUntil("linked2") { host.pairingState == .linked }

        XCTAssertEqual(host.phones.map(\.id), [offer2])
        XCTAssertEqual(host.relinkNotice, "Same phone, re-linked")
    }

    // MARK: - 6. 79B proof of possession: copied public key rejected, existing row untouched

    func testCopiedPhoneIdentityWithoutPrivateKeyRejectedInQRAndExistingRowUntouched() async throws {
        let binding = try makeBinding()
        let victimOffer = makeOfferID()
        let attackerOffer = makeOfferID()
        let nowMS: Int64 = 1_760_000_000_000
        let expires = Date(timeIntervalSince1970: Double(nowMS) / 1_000 + 180)
        let storage = IdentityMemoryStorage()
        let relay = IdentityMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(storage: storage, now: { nowMS })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(25))

        // Victim pairs legitimately with its own stable identity.
        let victim = makeIdentityKey()
        relay.nextOffer = NativeDeviceLinkOffer(linkID: victimOffer, accountBinding: binding.accountBinding, expiresAt: expires)
        host.beginPairing()
        try await waitUntil("victim offer") { if case .offer(let p) = host.pairingState { p.id == victimOffer } else { false } }
        guard case .offer(let vp) = host.pairingState, let vqr = vp.qrPayload else { return XCTFail() }
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: victimOffer, frame: try makeQRProofFrame(
            qrText: vqr, accountBinding: binding.accountBinding, ephemeral: .init(),
            transcriptIdentity: victim.bytes, identityPrivateForProof: victim.key, wireIdentity: victim.text
        )))
        try await waitUntil("victim linked") { host.pairingState == .linked }
        host.renamePhone(victimOffer, name: "Victim Phone")
        let snapshotBefore = try XCTUnwrap(try storage.load())

        // Attacker copies victim's public key but uses its own wrong private key (or none) for I.
        let attackerWrongKey = Curve25519.KeyAgreement.PrivateKey()
        for wrongPrivate: Curve25519.KeyAgreement.PrivateKey? in [nil, attackerWrongKey] {
            let attemptID = wrongPrivate == nil ? attackerOffer : makeOfferID()
            relay.nextOffer = NativeDeviceLinkOffer(linkID: attemptID, accountBinding: binding.accountBinding, expiresAt: expires)
            host.beginPairing()
            try await waitUntil("attacker offer") { if case .offer(let p) = host.pairingState { p.id == attemptID } else { false } }
            guard case .offer(let ap) = host.pairingState, let aqr = ap.qrPayload else { return XCTFail() }
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: attemptID, frame: try makeQRProofFrame(
                qrText: aqr, accountBinding: binding.accountBinding, ephemeral: .init(),
                transcriptIdentity: victim.bytes, identityPrivateForProof: wrongPrivate, wireIdentity: victim.text
            )))
            try await waitUntil("attacker rejected") { host.pairingState == .failed(.verification) }
            XCTAssertEqual(NativeDeviceLinkHost.PairingFailure.verification.message, "Pairing could not be verified.")
            XCTAssertEqual(host.phones.count, 1)
            XCTAssertEqual(host.phones.first?.id, victimOffer)
            XCTAssertEqual(host.phones.first?.name, "Victim Phone")
            XCTAssertNil(host.relinkNotice)
            XCTAssertFalse(relay.revoked.contains(victimOffer))
        }
        // Victim's link entry and keys in persisted storage are untouched.
        let storedBefore = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshotBefore) as? [String: Any])["links"] as! [String: [String: Any]]
        let storedAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(try storage.load())) as? [String: Any])["links"] as! [String: [String: Any]]
        XCTAssertEqual(Array(storedAfter.keys), [victimOffer])
        XCTAssertEqual(storedAfter[victimOffer]?["material"] as? NSDictionary, storedBefore[victimOffer]?["material"] as? NSDictionary)
    }

    func testCopiedPhoneIdentityWithoutPrivateKeyRejectedInTypedAndAllZeroRejected() async throws {
        let binding = try makeBinding()
        let nowMS: Int64 = 1_760_000_000_000
        let expires = Date(timeIntervalSince1970: Double(nowMS) / 1_000 + 180)
        let relay = IdentityMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(storage: IdentityMemoryStorage(), now: { nowMS })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(25))

        // 1. All-zero low-order X25519 identity point rejected immediately in QR.
        let zeroBytes = Data(repeating: 0, count: 32)
        let zeroText = NativeDeviceLinkCrypto.base64url(zeroBytes)
        let zeroOffer = makeOfferID()
        relay.nextOffer = NativeDeviceLinkOffer(linkID: zeroOffer, accountBinding: binding.accountBinding, expiresAt: expires)
        host.beginPairing()
        try await waitUntil("zero offer") { if case .offer(let p) = host.pairingState { p.id == zeroOffer } else { false } }
        guard case .offer(let zp) = host.pairingState, let zqr = zp.qrPayload else { return XCTFail() }
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: zeroOffer, frame: try makeQRProofFrame(
            qrText: zqr, accountBinding: binding.accountBinding, ephemeral: .init(),
            transcriptIdentity: zeroBytes, identityPrivateForProof: nil, wireIdentity: zeroText
        )))
        try await waitUntil("all-zero rejected") { host.pairingState == .failed(.verification) }
        XCTAssertTrue(host.phones.isEmpty)

        // 2. Typed mode: attacker copies victim's public key, passes commit/reveal, fails approval AEAD.
        let victim = makeIdentityKey()
        let typedOffer = makeOfferID()
        relay.nextOffer = NativeDeviceLinkOffer(linkID: typedOffer, accountBinding: binding.accountBinding, expiresAt: expires)
        relay.sentFrames.removeAll()
        host.beginPairing()
        try await waitUntil("typed offer") { if case .offer(let p) = host.pairingState { p.id == typedOffer } else { false } }
        guard case .offer(let tp) = host.pairingState, let code = tp.code else { return XCTFail() }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let nonce = try NativeDeviceLinkCrypto.randomBytes(count: 32)
        let commit = NativeDeviceLinkCrypto.typedCommitment(
            origin: Self.testOrigin, accountBinding: binding.accountBinding, offerId: typedOffer,
            phoneKey: ephemeral.publicKey.rawRepresentation, phoneNonce: nonce, phoneIdentity: victim.bytes
        )
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: typedOffer, frame: try encodeJSON([
            "type": "typed-commit", "offerId": typedOffer, "commitment": NativeDeviceLinkCrypto.base64url(commit),
        ])))
        try await waitUntil("frozen sent") { relay.sentFrames.count == 1 }
        let frozen = try JSONSerialization.jsonObject(with: try NativeDeviceLinkCrypto.decodeBase64url(relay.sentFrames[0].frame)) as! [String: String]
        let devicePub = try NativeDeviceLinkCrypto.decodeBase64url(frozen["devicePublicKey"]!, expectedLength: 32)
        let deviceNonce = try NativeDeviceLinkCrypto.decodeBase64url(frozen["deviceNonce"]!, expectedLength: 32)
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: typedOffer, frame: try encodeJSON([
            "type": "typed-reveal", "offerId": typedOffer,
            "phonePublicKey": NativeDeviceLinkCrypto.base64url(ephemeral.publicKey.rawRepresentation),
            "nonce": NativeDeviceLinkCrypto.base64url(nonce),
            "phoneIdentity": victim.text,
        ])))
        try await waitUntil("comparing") { if case .comparing(let c) = host.pairingState { c.id == typedOffer } else { false } }
        let tx = NativeDeviceLinkCrypto.transcript(
            mode: "typed", origin: Self.testOrigin, accountBinding: binding.accountBinding, offerId: typedOffer,
            deviceKey: devicePub, phoneKey: ephemeral.publicKey.rawRepresentation,
            typedFields: [nonce, commit, deviceNonce], phoneIdentity: victim.bytes
        )
        // Compute root WITHOUT victim's private key -> AEAD fails.
        let wrongRoot = try NativeDeviceLinkCrypto.root(identity: ephemeral, phoneKey: devicePub, transcript: tx, qrSecret: nil, identityShared: nil)
        let wrongKey = NativeDeviceLinkCrypto.key(root: wrongRoot, transcript: tx, role: "typed-phone-approval-aead")
        let aad = NativeDeviceLinkCrypto.framed([NativeDeviceLinkCrypto.domain, "typed-phone-approval"].map(NativeDeviceLinkCrypto.utf8) + [tx])
        let sealed = try ChaChaPoly.seal(Data(code.utf8), using: wrongKey, authenticating: aad)
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: typedOffer, frame: try encodeJSON([
            "type": "typed-phone-approval", "offerId": typedOffer,
            "nonce": NativeDeviceLinkCrypto.base64url(Data(sealed.nonce)),
            "ciphertext": NativeDeviceLinkCrypto.base64url(sealed.ciphertext),
            "tag": NativeDeviceLinkCrypto.base64url(sealed.tag),
        ])))
        try await waitUntil("typed copied key rejected") { host.pairingState == .failed(.verification) }
        XCTAssertTrue(host.phones.isEmpty)
    }

    func testRelinkNoticeAndRedForgetButtonRender() {
        for scheme in [ColorScheme.light, .dark] {
            let host = NativeDeviceLinkHost.preview(
                isEnabled: true,
                phones: [.init(id: "p1", name: "iPhone", displayName: "iPhone", linkedAt: Date(), lastSeenAt: Date(), status: nil, connectionStatus: .online)],
                relinkNotice: "Same phone, re-linked"
            )
            let view = Form {
                NativeLinkedPhonesSettingsView(host: host, initialConfirmingPhoneID: "p1")
            }
            .formStyle(.grouped)
            .environment(\.fusionMotionDisabled, true)
            .preferredColorScheme(scheme)
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(x: 0, y: 0, width: 680, height: 600)
            hosting.layoutSubtreeIfNeeded()
        }
    }
}

private final class IdentityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64
    init(ms: Int64) { value = ms }
    var ms: Int64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class IdentityMemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func replace(_ data: Data, expected: Data?) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}

private final class IdentityMockRelay: NativeDeviceLinkRelaying, @unchecked Sendable {
    let binding: NativeDeviceLinkBinding
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<NativeDeviceLinkEvent, any Error>.Continuation?
    private var queued: [NativeDeviceLinkEvent] = []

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
    func confirm(linkID: String) async throws -> Bool { true }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {}
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws {}
    func acknowledge(id: String) async throws {}
    func revoke(linkID: String) async throws { revoked.append(linkID) }
}
