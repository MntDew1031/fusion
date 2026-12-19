import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeComputerIdentityTests: XCTestCase {
    private typealias AgreementKey = Curve25519.KeyAgreement.PrivateKey

    private let origin = "http://127.0.0.1:3412"
    private let account = "fdla1_" + NativeDeviceLinkCrypto.base64url(Data(repeating: 0x4a, count: 32))
    private let now: Int64 = 1_800_000_000_000

    func testInstallIdentityStaysStableAcrossOffersAndReload() throws {
        let identity = AgreementKey().rawRepresentation
        let firstCeremony = try NativeDeviceLinkPairing(identity: identity)
        let first = try begin(firstCeremony, number: 1)
        let standard = try qr(first.qrPayload)
        let enhanced = try qr(XCTUnwrap(first.identityQRPayload))
        XCTAssertEqual(Set(standard.keys), ["version", "mode", "origin", "offerId", "devicePublicKey", "secret"])
        XCTAssertEqual(Set(enhanced.keys), Set(standard.keys).union(["computerIdentity"]))
        XCTAssertEqual(standard["offerId"] as? String, enhanced["offerId"] as? String)
        XCTAssertEqual(standard["devicePublicKey"] as? String, enhanced["devicePublicKey"] as? String)
        XCTAssertNotEqual(standard["secret"] as? String, enhanced["secret"] as? String)
        XCTAssertNotEqual(enhanced["computerIdentity"] as? String, enhanced["devicePublicKey"] as? String)

        firstCeremony.cancel()
        let second = try begin(firstCeremony, number: 2)
        let secondQR = try qr(XCTUnwrap(second.identityQRPayload))
        let reloaded = try NativeDeviceLinkPairing(identity: identity)
        let third = try begin(reloaded, number: 3)
        let thirdQR = try qr(XCTUnwrap(third.identityQRPayload))
        let expected = try AgreementKey(rawRepresentation: identity).publicKey.rawRepresentation
        for offer in [enhanced, secondQR, thirdQR] {
            XCTAssertEqual(try bytes("computerIdentity", in: offer), expected)
        }
        XCTAssertEqual(Set(try [enhanced, secondQR, thirdQR].map { try bytes("devicePublicKey", in: $0) }).count, 3)
    }

    func testStandardAndIdentityQRBothPairWithIndependentPhone() throws {
        for enhanced in [false, true] {
            let pairing = try NativeDeviceLinkPairing(identity: AgreementKey().rawRepresentation)
            let offer = try begin(pairing, number: 4)
            let input = try qr(enhanced ? XCTUnwrap(offer.identityQRPayload) : offer.qrPayload)
            let phone = AgreementKey()
            let phoneIdentity = enhanced ? AgreementKey() : nil
            let computerKey = try bytes("devicePublicKey", in: input)
            let computerIdentity = try enhanced ? bytes("computerIdentity", in: input) : nil
            let transcript = transcript(mode: "qr", offer: offer.offerId, computerKey: computerKey, phone: phone,
                phoneIdentity: phoneIdentity?.publicKey.rawRepresentation, computerIdentity: computerIdentity)
            let phoneRoot = try root(phone: phone, computerKey: computerKey, transcript: transcript,
                qrSecret: bytes("secret", in: input), phoneIdentity: phoneIdentity, computerIdentity: computerIdentity)
            let proof = qrProof(phone: phone, root: phoneRoot, transcript: transcript,
                phoneIdentity: phoneIdentity?.publicKey.rawRepresentation, computerIdentity: computerIdentity)
            let completion = try pairing.receive(frame("qr-phone-proof", offer: offer.offerId, fields: proof),
                                                 offerId: offer.offerId, now: now)
            guard case .completed(let reply, let link) = completion else {
                return XCTFail("Expected a paired link after the QR phone proof")
            }
            XCTAssertTrue(try verify(reply, root: phoneRoot, transcript: transcript, role: "qr-device-confirmation"))
            XCTAssertEqual(link.localPublicKey, encode(computerKey))
            XCTAssertEqual(link.peerIdentity, phoneIdentity.map { encode($0.publicKey.rawRepresentation) })
            XCTAssertEqual(link.sendKey, key(phoneRoot, transcript, "device-to-phone").withUnsafeBytes { Data($0) })
            XCTAssertEqual(link.receiveKey, key(phoneRoot, transcript, "phone-to-device").withUnsafeBytes { Data($0) })
        }
    }

    func testIdentityQRProofCannotSwitchToStandardQR() throws {
        let pairing = try NativeDeviceLinkPairing(identity: AgreementKey().rawRepresentation)
        let offer = try begin(pairing, number: 5)
        let input = try qr(XCTUnwrap(offer.identityQRPayload))
        let phone = AgreementKey()
        let computerKey = try bytes("devicePublicKey", in: input)
        let transcript = transcript(mode: "qr", offer: offer.offerId, computerKey: computerKey, phone: phone)
        let phoneRoot = try root(phone: phone, computerKey: computerKey, transcript: transcript,
                                qrSecret: bytes("secret", in: input))
        let proof = qrProof(phone: phone, root: phoneRoot, transcript: transcript)
        XCTAssertThrowsError(try pairing.receive(frame("qr-phone-proof", offer: offer.offerId, fields: proof),
                                                  offerId: offer.offerId, now: now))
        XCTAssertNil(pairing.activeOfferID)
    }

    func testStubPhoneRejectsCopiedComputerIdentityWithUnrelatedAgreement() throws {
        let advertisedIdentity = AgreementKey().publicKey.rawRepresentation
        let unrelatedIdentity = AgreementKey().publicKey.rawRepresentation
        let perOfferKey = AgreementKey().publicKey.rawRepresentation
        let phone = AgreementKey()
        let secret = Data(repeating: 3, count: 16)
        let offer = encode(Data(repeating: 6, count: 24))
        let transcript = transcript(mode: "qr", offer: offer, computerKey: perOfferKey, phone: phone,
                                    computerIdentity: advertisedIdentity)
        let proofRoot = try root(phone: phone, computerKey: perOfferKey, transcript: transcript,
                                 qrSecret: secret, computerIdentity: unrelatedIdentity)
        let stubRoot = try root(phone: phone, computerKey: perOfferKey, transcript: transcript,
                                qrSecret: secret, computerIdentity: advertisedIdentity)
        let reply = try frame("qr-device-proof", offer: offer, fields: [
            "mac": encode(mac(proofRoot, transcript, "qr-device-confirmation"))
        ])
        XCTAssertFalse(try verify(reply, root: stubRoot, transcript: transcript, role: "qr-device-confirmation"))
    }

    func testTypedOptInProvesComputerIdentityAndStandardTypedReplyStaysExact() throws {
        for optIn in [false, true] {
            let pairing = try NativeDeviceLinkPairing(identity: AgreementKey().rawRepresentation)
            let offer = try begin(pairing, number: 7)
            let phone = AgreementKey()
            let phoneKey = phone.publicKey.rawRepresentation
            let phoneNonce = Data(repeating: 0x27, count: 32)
            let commitment = Data(SHA256.hash(data: framed(text("fusion-device-link-v1", "typed-commit",
                origin, account, offer.offerId) + [phoneKey, phoneNonce])))
            var commit: [String: Any] = ["commitment": encode(commitment)]
            if optIn { commit["acceptComputerIdentity"] = true }
            let answer = try pairing.receive(frame("typed-commit", offer: offer.offerId, fields: commit),
                                             offerId: offer.offerId, now: now)
            guard case .send(let frozen) = answer else { return XCTFail("Expected the frozen device key") }
            let frozenFields = try payload(frozen)
            var expectedFields: Set<String> = ["type", "offerId", "devicePublicKey", "deviceNonce"]
            if optIn { expectedFields.insert("computerIdentity") }
            XCTAssertEqual(Set(frozenFields.keys), expectedFields)
            let computerIdentity = try optIn ? bytes("computerIdentity", in: frozenFields) : nil
            let computerKey = try bytes("devicePublicKey", in: frozenFields)
            let transcript = try transcript(mode: "typed", offer: offer.offerId, computerKey: computerKey, phone: phone,
                typed: [phoneNonce, commitment, bytes("deviceNonce", in: frozenFields)], computerIdentity: computerIdentity)
            let phoneRoot = try root(phone: phone, computerKey: computerKey, transcript: transcript,
                                     computerIdentity: computerIdentity)
            let reveal = try frame("typed-reveal", offer: offer.offerId, fields: [
                "phonePublicKey": encode(phoneKey), "nonce": encode(phoneNonce)
            ])
            let words = try pairing.receive(reveal, offerId: offer.offerId, now: now)
            XCTAssertEqual(words, .words(NativeDeviceLinkCrypto.comparisonWords(transcript)))
            XCTAssertEqual(try pairing.approveWords(now: now), .waiting)
            let sealed = try ChaChaPoly.seal(Data(offer.code.utf8),
                using: key(phoneRoot, transcript, "typed-phone-approval-aead"),
                authenticating: framed(text("fusion-device-link-v1", "typed-phone-approval") + [transcript]))
            let approval = try frame("typed-phone-approval", offer: offer.offerId, fields: [
                "nonce": sealed.nonce.withUnsafeBytes { encode(Data($0)) },
                "ciphertext": encode(sealed.ciphertext), "tag": encode(sealed.tag)
            ])
            let completion = try pairing.receive(approval, offerId: offer.offerId, now: now)
            guard case .completed(let reply, _) = completion else { return XCTFail("Expected typed confirmation") }
            XCTAssertTrue(try verify(reply, root: phoneRoot, transcript: transcript, role: "typed-device-approved"))
        }
    }

    private func begin(_ pairing: NativeDeviceLinkPairing, number: UInt8) throws -> NativeDeviceLinkPairing.Display {
        try pairing.begin(origin: origin, accountBinding: account,
                          offerId: encode(Data(repeating: number, count: 24)),
                          expiresAt: now + 300_000, now: now, includeComputerIdentityQR: true)
    }

    private func qr(_ text: String) throws -> [String: Any] { try NativeDeviceLinkWire.parseObject(Data(text.utf8)) }

    private func payload(_ text: String) throws -> [String: Any] {
        try NativeDeviceLinkWire.parseObject(NativeDeviceLinkCrypto.decodeBase64url(text))
    }

    private func frame(_ type: String, offer: String, fields: [String: Any]) throws -> String {
        var frame = fields
        frame["type"] = type
        frame["offerId"] = offer
        return try encode(JSONSerialization.data(withJSONObject: frame))
    }

    private func encode(_ data: Data) -> String { NativeDeviceLinkCrypto.base64url(data) }

    private func bytes(_ field: String, in object: [String: Any]) throws -> Data {
        try NativeDeviceLinkCrypto.decodeBase64url(XCTUnwrap(object[field] as? String))
    }

    private func text(_ items: String...) -> [Data] { items.map { Data($0.utf8) } }

    private func framed(_ fields: [Data]) -> Data {
        var result = Data()
        for field in fields {
            var length = UInt32(field.count).bigEndian
            withUnsafeBytes(of: &length) { result.append(contentsOf: $0) }
            result.append(field)
        }
        return result
    }

    private func transcript(mode: String, offer: String, computerKey: Data, phone: AgreementKey, typed: [Data] = [],
                            phoneIdentity: Data? = nil, computerIdentity: Data? = nil) -> Data {
        var fields = text("fusion-device-link-v1", mode, origin, account, offer)
            + [computerKey, phone.publicKey.rawRepresentation] + typed
        if let phoneIdentity { fields.append(phoneIdentity) }
        if let computerIdentity { fields += text("computer-identity") + [computerIdentity] }
        return framed(fields)
    }

    private func root(phone: AgreementKey, computerKey: Data, transcript: Data, qrSecret: Data? = nil,
                      phoneIdentity: AgreementKey? = nil, computerIdentity: Data? = nil) throws -> SymmetricKey {
        let ephemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: computerKey)
        var input = transcript
        if let phoneIdentity {
            let agreement = try phoneIdentity.sharedSecretFromKeyAgreement(with: ephemeral)
            agreement.withUnsafeBytes { input.append(contentsOf: $0) }
        }
        if let computerIdentity {
            let publicKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: computerIdentity)
            let agreement = try phone.sharedSecretFromKeyAgreement(with: publicKey)
            agreement.withUnsafeBytes { input.append(contentsOf: $0) }
        }
        let salt = qrSecret.map { Data(HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: $0))) }
            ?? Data(SHA256.hash(data: input))
        return try phone.sharedSecretFromKeyAgreement(with: ephemeral)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                sharedInfo: framed(text("fusion-device-link-v1", "pairing-root")), outputByteCount: 32)
    }

    private func key(_ root: SymmetricKey, _ transcript: Data, _ role: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: root, salt: Data(SHA256.hash(data: transcript)),
                              info: framed(text("fusion-device-link-v1", role)), outputByteCount: 32)
    }

    private func mac(_ root: SymmetricKey, _ transcript: Data, _ role: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: framed(text("fusion-device-link-v1", role) + [transcript]),
                                             using: key(root, transcript, role)))
    }

    private func verify(_ frame: String, root: SymmetricKey, transcript: Data, role: String) throws -> Bool {
        try HMAC<SHA256>.isValidAuthenticationCode(bytes("mac", in: payload(frame)),
            authenticating: framed(text("fusion-device-link-v1", role) + [transcript]),
            using: key(root, transcript, role))
    }

    private func qrProof(phone: AgreementKey, root: SymmetricKey, transcript: Data,
                         phoneIdentity: Data? = nil, computerIdentity: Data? = nil) -> [String: String] {
        var result = ["phonePublicKey": encode(phone.publicKey.rawRepresentation),
                      "mac": encode(mac(root, transcript, "qr-phone-confirmation"))]
        if let phoneIdentity { result["phoneIdentity"] = encode(phoneIdentity) }
        if let computerIdentity { result["computerIdentity"] = encode(computerIdentity) }
        return result
    }
}
