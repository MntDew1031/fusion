import CoreFoundation
import CryptoKit
import Foundation

/// Controller-role pairing primitives ported from the iOS reference controller.
/// Reuses `NativeDeviceLinkCrypto` and `NativeDeviceLinkWire` directly so the
/// Mac holds the computer role (`NativeDeviceLinkPairing`) and controller role
/// side by side without forking host-side files.
struct NativeRavenQRPayload: Equatable, Sendable {
    let origin: String
    let offerID: String
    let devicePublicKey: String
    fileprivate let secret: Data
}

enum NativeRavenControllerCrypto {
    static let codeAlphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
    static let maximumPairingLifetime: TimeInterval = 300

    /// Parses and validates a pasted or scanned QR pairing payload before any
    /// relay request is sent.
    static func parseQR(_ raw: String, signedInOrigin: String) throws -> NativeRavenQRPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096,
              let data = trimmed.data(using: .utf8) else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        let fields = try NativeDeviceLinkWire.parseObject(data)
        try NativeDeviceLinkWire.requireKeys(fields, ["version", "mode", "origin", "offerId", "devicePublicKey", "secret"])
        guard let version = fields["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(),
              version == 1,
              fields["mode"] as? String == "qr",
              fields["origin"] as? String == signedInOrigin,
              let offerID = fields["offerId"] as? String,
              let devicePublicKey = fields["devicePublicKey"] as? String,
              let secretText = fields["secret"] as? String else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        _ = try NativeDeviceLinkCrypto.decodeBase64url(offerID, expectedLength: 24)
        _ = try NativeDeviceLinkCrypto.decodeBase64url(devicePublicKey, expectedLength: 32)
        let secret = try NativeDeviceLinkCrypto.decodeBase64url(secretText, expectedLength: 16)
        return NativeRavenQRPayload(origin: signedInOrigin, offerID: offerID,
                                    devicePublicKey: devicePublicKey, secret: secret)
    }

    static func normalizedCode(_ raw: String) -> String? {
        let cleaned = raw.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard cleaned.utf8.count == 6, cleaned.utf8.allSatisfy({ codeAlphabet.contains($0) }) else {
            return nil
        }
        return cleaned
    }
}

final class NativeRavenQRController {
    private let ceremony: RavenPairingCeremony
    private var secret: Data
    private let peerPublicKey: String

    init(qr: NativeRavenQRPayload, accountBinding: String,
         identity: Curve25519.KeyAgreement.PrivateKey = .init(),
         expiresAt: Date, now: @escaping () -> Date = Date.init) throws {
        ceremony = try RavenPairingCeremony(origin: qr.origin, accountBinding: accountBinding,
                                            identity: identity, offerID: qr.offerID,
                                            expiresAt: expiresAt, now: now)
        self.secret = qr.secret
        peerPublicKey = qr.devicePublicKey
    }

    func start() throws -> String {
        do {
            try ceremony.check(.initial)
            let tx = try ceremony.transcript(mode: "qr", peerPublicKey: peerPublicKey)
            try ceremony.derive(peerPublicKey: peerPublicKey, transcript: tx, qrSecret: secret)
            clearSecret()
            ceremony.stage = .proof
            let mac = try ceremony.proof(role: "qr-phone-confirmation")
            return try ceremony.encode(type: "qr-phone-proof", fields: [
                "phonePublicKey": ceremony.localPublicKey,
                "mac": NativeDeviceLinkCrypto.base64url(mac),
            ])
        } catch {
            cancel()
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    func finish(_ frame: String) throws -> NativeDeviceLinkMaterial {
        defer { cancel() }
        try ceremony.check(.proof)
        try ceremony.verifyProof(frame: frame, type: "qr-device-proof", role: "qr-device-confirmation")
        return try ceremony.material(peerPublicKey: peerPublicKey)
    }

    var deadline: Date { ceremony.deadline }

    func cancel() {
        clearSecret()
        ceremony.cancel()
    }

    private func clearSecret() {
        guard !secret.isEmpty else { return }
        secret.resetBytes(in: 0..<secret.count)
        secret.removeAll()
    }

    deinit { cancel() }
}

final class NativeRavenTypedController {
    private let ceremony: RavenPairingCeremony
    private var code: Data
    private var nonce: Data
    private let commitment: Data
    private var peerPublicKey: String?

    init(offerID: String, code: String, origin: String, accountBinding: String,
         identity: Curve25519.KeyAgreement.PrivateKey = .init(),
         expiresAt: Date,
         now: @escaping () -> Date = Date.init,
         randomBytes: (Int) throws -> Data = NativeDeviceLinkCrypto.randomBytes) throws {
        guard let normalized = NativeRavenControllerCrypto.normalizedCode(code) else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        ceremony = try RavenPairingCeremony(origin: origin, accountBinding: accountBinding,
                                            identity: identity, offerID: offerID,
                                            expiresAt: expiresAt, now: now)
        self.code = Data(normalized.utf8)
        let generatedNonce = try randomBytes(32)
        guard generatedNonce.count == 32 else { throw NativeDeviceLinkWireError.invalidPairing }
        nonce = generatedNonce
        commitment = NativeDeviceLinkCrypto.typedCommitment(
            origin: origin, accountBinding: accountBinding, offerId: offerID,
            phoneKey: identity.publicKey.rawRepresentation, phoneNonce: generatedNonce
        )
    }

    func commit() throws -> String {
        do {
            try ceremony.check(.initial)
            ceremony.stage = .committed
            return try ceremony.encode(type: "typed-commit", fields: [
                "commitment": NativeDeviceLinkCrypto.base64url(commitment),
            ])
        } catch {
            cancel()
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    func reveal(_ frame: String) throws -> String {
        do {
            try ceremony.check(.committed)
            let fields = try ceremony.decode(frame: frame, type: "typed-frozen-key",
                                             extras: ["devicePublicKey", "deviceNonce"])
            guard let key = fields["devicePublicKey"] as? String,
                  let nonceText = fields["deviceNonce"] as? String else {
                throw NativeDeviceLinkWireError.invalidPairing
            }
            _ = try NativeDeviceLinkCrypto.decodeBase64url(key, expectedLength: 32)
            let deviceNonce = try NativeDeviceLinkCrypto.decodeBase64url(nonceText, expectedLength: 32)
            let tx = try ceremony.transcript(mode: "typed", peerPublicKey: key,
                                             typedFields: [nonce, commitment, deviceNonce])
            try ceremony.derive(peerPublicKey: key, transcript: tx, qrSecret: nil)
            peerPublicKey = key
            ceremony.stage = .words
            return try ceremony.encode(type: "typed-reveal", fields: [
                "phonePublicKey": ceremony.localPublicKey,
                "nonce": NativeDeviceLinkCrypto.base64url(nonce),
            ])
        } catch {
            cancel()
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    func comparisonWords() throws -> [String] {
        do {
            try ceremony.check(ceremony.stage == .approved ? .approved : .words)
            guard let tx = ceremony.transcript else { throw NativeDeviceLinkWireError.invalidPairing }
            return NativeDeviceLinkCrypto.comparisonWords(tx)
        } catch {
            cancel()
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    /// Invoke only after an explicit local comparison of all four words.
    func approveWords() throws -> String {
        do {
            try ceremony.check(.words)
            guard let root = ceremony.root, let tx = ceremony.transcript else {
                throw NativeDeviceLinkWireError.invalidPairing
            }
            let key = NativeDeviceLinkCrypto.key(root: root, transcript: tx, role: "typed-phone-approval-aead")
            let aad = NativeDeviceLinkCrypto.framed(
                [NativeDeviceLinkCrypto.domain, "typed-phone-approval"].map(NativeDeviceLinkCrypto.utf8) + [tx]
            )
            let sealed = try ChaChaPoly.seal(code, using: key, authenticating: aad)
            ceremony.stage = .approved
            clearInputs()
            return try ceremony.encode(type: "typed-phone-approval", fields: [
                "nonce": NativeDeviceLinkCrypto.base64url(Data(sealed.nonce)),
                "ciphertext": NativeDeviceLinkCrypto.base64url(sealed.ciphertext),
                "tag": NativeDeviceLinkCrypto.base64url(sealed.tag),
            ])
        } catch {
            cancel()
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    func rejectWords() throws -> String {
        defer { cancel() }
        try ceremony.check(.words)
        let mac = try ceremony.proof(role: "typed-phone-rejected")
        return try ceremony.encode(type: "typed-phone-rejection", fields: [
            "mac": NativeDeviceLinkCrypto.base64url(mac),
        ])
    }

    func finish(_ frame: String) throws -> NativeDeviceLinkMaterial {
        defer { cancel() }
        try ceremony.check(.approved)
        try ceremony.verifyProof(frame: frame, type: "typed-device-proof", role: "typed-device-approved")
        guard let peerPublicKey else { throw NativeDeviceLinkWireError.invalidPairing }
        return try ceremony.material(peerPublicKey: peerPublicKey)
    }

    var deadline: Date { ceremony.deadline }

    private func clearInputs() {
        if !code.isEmpty {
            code.resetBytes(in: 0..<code.count)
            code.removeAll()
        }
        if !nonce.isEmpty {
            nonce.resetBytes(in: 0..<nonce.count)
            nonce.removeAll()
        }
    }

    func cancel() {
        clearInputs()
        peerPublicKey = nil
        ceremony.cancel()
    }

    deinit { cancel() }
}

private final class RavenPairingCeremony {
    enum Stage { case initial, committed, words, approved, proof, ended }

    let origin: String
    let accountBinding: String
    let identity: Curve25519.KeyAgreement.PrivateKey
    let offerID: String
    let deadline: Date
    let now: () -> Date

    var stage: Stage = .initial
    var root: SymmetricKey?
    var transcript: Data?

    var localPublicKey: String {
        NativeDeviceLinkCrypto.base64url(identity.publicKey.rawRepresentation)
    }

    init(origin: String, accountBinding: String, identity: Curve25519.KeyAgreement.PrivateKey,
         offerID: String, expiresAt: Date, now: @escaping () -> Date) throws {
        try NativeDeviceLinkCrypto.validate(origin: origin, accountBinding: accountBinding, offerId: offerID)
        let current = now()
        guard current.timeIntervalSince1970.isFinite, expiresAt.timeIntervalSince1970.isFinite,
              expiresAt > current else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        self.origin = origin
        self.accountBinding = accountBinding
        self.identity = identity
        self.offerID = offerID
        self.now = now
        self.deadline = min(expiresAt, current.addingTimeInterval(NativeRavenControllerCrypto.maximumPairingLifetime))
    }

    func check(_ expected: Stage) throws {
        guard stage == expected, now() < deadline else {
            cancel()
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    func transcript(mode: String, peerPublicKey: String, typedFields: [Data] = []) throws -> Data {
        let deviceKey = try NativeDeviceLinkCrypto.decodeBase64url(peerPublicKey, expectedLength: 32)
        return NativeDeviceLinkCrypto.transcript(
            mode: mode, origin: origin, accountBinding: accountBinding, offerId: offerID,
            deviceKey: deviceKey, phoneKey: identity.publicKey.rawRepresentation, typedFields: typedFields
        )
    }

    func derive(peerPublicKey: String, transcript: Data, qrSecret: Data?) throws {
        let deviceKey = try NativeDeviceLinkCrypto.decodeBase64url(peerPublicKey, expectedLength: 32)
        self.root = try NativeDeviceLinkCrypto.root(identity: identity, phoneKey: deviceKey,
                                                    transcript: transcript, qrSecret: qrSecret)
        self.transcript = transcript
    }

    func proof(role: String) throws -> Data {
        guard let root, let transcript else { throw NativeDeviceLinkWireError.invalidPairing }
        return NativeDeviceLinkCrypto.proof(root: root, transcript: transcript, role: role)
    }

    func verifyProof(frame: String, type: String, role: String) throws {
        guard let root, let transcript else { throw NativeDeviceLinkWireError.invalidPairing }
        let fields = try decode(frame: frame, type: type, extras: ["mac"])
        guard let macText = fields["mac"] as? String else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        let mac = try NativeDeviceLinkCrypto.decodeBase64url(macText, expectedLength: 32)
        guard NativeDeviceLinkCrypto.verify(mac, root: root, transcript: transcript, role: role) else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    func material(peerPublicKey: String) throws -> NativeDeviceLinkMaterial {
        guard let root, let transcript else { throw NativeDeviceLinkWireError.invalidPairing }
        func keyBytes(_ role: String) -> Data {
            NativeDeviceLinkCrypto.key(root: root, transcript: transcript, role: role).withUnsafeBytes { Data($0) }
        }
        return NativeDeviceLinkMaterial(
            origin: origin, accountBinding: accountBinding, linkId: offerID,
            localPublicKey: localPublicKey, peerPublicKey: peerPublicKey,
            sendKey: keyBytes("phone-to-device"), receiveKey: keyBytes("device-to-phone")
        )
    }

    func encode(type: String, fields: [String: String]) throws -> String {
        var payload = fields
        payload["type"] = type
        payload["offerId"] = offerID
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return NativeDeviceLinkCrypto.base64url(data)
    }

    func decode(frame: String, type: String, extras: Set<String>) throws -> [String: Any] {
        let bytes = try NativeDeviceLinkCrypto.decodeBase64url(frame, limit: 4096)
        let fields = try NativeDeviceLinkWire.parseObject(bytes)
        try NativeDeviceLinkWire.requireKeys(fields, extras.union(["type", "offerId"]))
        guard fields["type"] as? String == type, fields["offerId"] as? String == offerID else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        return fields
    }

    func cancel() {
        root = nil
        transcript = nil
        stage = .ended
    }
}
