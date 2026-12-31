import CryptoKit
import Foundation
import Security

struct NativeDeviceLinkMaterial: Codable, Equatable, Sendable {
    let origin: String
    let accountBinding: String
    let linkId: String
    let localPublicKey: String
    let peerPublicKey: String
    let peerIdentity: String?
    let sendKey: Data
    let receiveKey: Data

    init(origin: String, accountBinding: String, linkId: String, localPublicKey: String,
         peerPublicKey: String, peerIdentity: String? = nil, sendKey: Data, receiveKey: Data) {
        self.origin = origin
        self.accountBinding = accountBinding
        self.linkId = linkId
        self.localPublicKey = localPublicKey
        self.peerPublicKey = peerPublicKey
        self.peerIdentity = peerIdentity
        self.sendKey = sendKey
        self.receiveKey = receiveKey
    }
}

enum NativeDeviceLinkCrypto {
    static let domain = "fusion-device-link-v1"

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64url(_ value: String, expectedLength: Int? = nil, limit: Int = 72 * 1024) throws -> Data {
        guard !value.isEmpty, value.utf8.count <= ((expectedLength ?? limit) * 4 + 2) / 3,
              value.utf8.allSatisfy(NativeDeviceLinkWire.isURLByte), value.utf8.count % 4 != 1 else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
        let restored = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - restored.utf8.count % 4) % 4
        guard let bytes = Data(base64Encoded: restored + String(repeating: "=", count: padding)),
              expectedLength.map({ bytes.count == $0 }) ?? (bytes.count <= limit), base64url(bytes) == value else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
        return bytes
    }

    static func accountBinding(issuer: String, ownerID: String) -> String {
        "fdla1_" + base64url(hash(Data("fusion-device-link-account-v1\0\(issuer)\0\(ownerID)".utf8)))
    }

    static func validate(origin: String, accountBinding: String, offerId: String) throws {
        guard origin.utf8.count <= 500, origin.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
              let parts = URLComponents(string: origin), let scheme = parts.scheme,
              let rawHost = parts.host, !rawHost.isEmpty, parts.user == nil, parts.password == nil,
              parts.path.isEmpty, parts.query == nil, parts.fragment == nil else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        let lowerHost = rawHost.lowercased()
        let host = lowerHost.contains(":") && !lowerHost.hasPrefix("[") ? "[\(lowerHost)]" : lowerHost
        let loopback = ["localhost", "127.0.0.1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && loopback),
              parts.port.map({ (1...65535).contains($0) }) ?? true else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = parts.port == defaultPort ? "" : parts.port.map { ":\($0)" } ?? ""
        guard origin == "\(scheme)://\(host)\(port)", accountBinding.hasPrefix("fdla1_") else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        _ = try decodeBase64url(String(accountBinding.dropFirst(6)), expectedLength: 32)
        _ = try decodeBase64url(offerId, expectedLength: 24)
    }

    static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        return Data(bytes)
    }

    static func framed(_ fields: [Data]) -> Data {
        var output = Data()
        for bytes in fields {
            var length = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { output.append(contentsOf: $0) }
            output.append(bytes)
        }
        return output
    }

    static func utf8(_ value: String) -> Data { Data(value.utf8) }

    static func hash(_ value: Data) -> Data { Data(SHA256.hash(data: value)) }

    static func transcript(mode: String, origin: String, accountBinding: String, offerId: String,
                           deviceKey: Data, phoneKey: Data, typedFields: [Data] = [],
                           phoneIdentity: Data? = nil, computerIdentity: Data? = nil) -> Data {
        var fields = [domain, mode, origin, accountBinding, offerId].map(utf8)
            + [deviceKey, phoneKey] + typedFields
        if let phoneIdentity { fields.append(phoneIdentity) }
        if let computerIdentity { fields += [utf8("computer-identity"), computerIdentity] }
        return framed(fields)
    }

    static func typedCommitment(origin: String, accountBinding: String, offerId: String,
                                phoneKey: Data, phoneNonce: Data, phoneIdentity: Data? = nil) -> Data {
        var fields = [domain, "typed-commit", origin, accountBinding, offerId].map(utf8) + [phoneKey, phoneNonce]
        if let phoneIdentity { fields.append(phoneIdentity) }
        return hash(framed(fields))
    }

    static func identitySharedSecret(identity: Curve25519.KeyAgreement.PrivateKey, peerKey: Data) throws -> Data {
        let peer: Curve25519.KeyAgreement.PublicKey
        do { peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerKey) }
        catch { throw NativeDeviceLinkWireError.invalidIdentity }
        let agreement: SharedSecret
        do { agreement = try identity.sharedSecretFromKeyAgreement(with: peer) }
        catch { throw NativeDeviceLinkWireError.invalidIdentity }
        guard agreement.withUnsafeBytes({ !$0.allSatisfy({ $0 == 0 }) }) else {
            throw NativeDeviceLinkWireError.invalidIdentity
        }
        return agreement.withUnsafeBytes { Data($0) }
    }

    static func root(identity: Curve25519.KeyAgreement.PrivateKey, phoneKey: Data,
                     transcript: Data, qrSecret: Data?, identityShared: Data? = nil,
                     computerIdentityShared: Data? = nil) throws -> SymmetricKey {
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: phoneKey)
        let agreement = try identity.sharedSecretFromKeyAgreement(with: peer)
        guard agreement.withUnsafeBytes({ !$0.allSatisfy({ $0 == 0 }) }) else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        var saltInput = transcript
        defer {
            if identityShared != nil || computerIdentityShared != nil {
                saltInput.resetBytes(in: 0..<saltInput.count)
            }
        }
        for shared in [identityShared, computerIdentityShared].compactMap({ $0 }) {
            guard shared.count == 32, !shared.allSatisfy({ $0 == 0 }) else {
                throw NativeDeviceLinkWireError.invalidIdentity
            }
            saltInput.append(shared)
        }
        let salt = qrSecret.map { Data(HMAC<SHA256>.authenticationCode(for: saltInput, using: SymmetricKey(data: $0))) }
            ?? hash(saltInput)
        return agreement.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                sharedInfo: framed([domain, "pairing-root"].map(utf8)),
                                                outputByteCount: 32)
    }

    static func key(root: SymmetricKey, transcript: Data, role: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: root, salt: hash(transcript),
                              info: framed([domain, role].map(utf8)), outputByteCount: 32)
    }

    static func proof(root: SymmetricKey, transcript: Data, role: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: framed([utf8(domain), utf8(role), transcript]),
                                             using: key(root: root, transcript: transcript, role: role)))
    }

    static func verify(_ mac: Data, root: SymmetricKey, transcript: Data, role: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: framed([utf8(domain), utf8(role), transcript]),
                                              using: key(root: root, transcript: transcript, role: role))
    }

    static func equalCode(_ received: Data, _ expected: Data, root: SymmetricKey) -> Bool {
        let verifier = HMAC<SHA256>.authenticationCode(for: expected, using: root)
        return HMAC<SHA256>.isValidAuthenticationCode(verifier, authenticating: received, using: root)
    }

    static func comparisonWords(_ transcript: Data) -> [String] {
        let prefixes = "amber azure brisk bronze calm cedar coral crisp dawn deep dusk fair fern frost gold green ivory jade lake light lilac lime lunar mist navy oak pale pine plum rose ruby silver".split(separator: " ")
        let nouns = "acorn apple arch badger bay beach birch bird brook cloud crane dune eagle elm field finch fox grove hare hill iris kite leaf moon moss otter owl pear reed rock seal star".split(separator: " ")
        let bits = hash(transcript).prefix(5).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return [30, 20, 10, 0].map { shift in
            let index = Int((bits >> shift) & 1023)
            return String(prefixes[index >> 5]) + String(nouns[index & 31])
        }
    }
}

enum NativeDeviceLinkReceiveIssue: String, Codable {
    case counterGapRecovered
    case frameNotAuthenticated
    case receiveCounterExhausted
}

/// An opaque failed delivery is not an authenticated receipt. Track it only
/// long enough to avoid repeat work and recognize a stalled receive position.
struct NativeDeviceLinkReceiveFailures {
    private struct Delivery {
        let id: String
        let digest: Data
        let stream: UUID
        // Already unreadable before an earlier authenticated frame.
        let passed: Bool
    }

    private static let capacity = 64
    private static let repairThreshold = 3
    private static let minimumRetryInterval: Int64 = 5_000
    private var deliveries: [Delivery] = []
    private var lastCountedStream: UUID?
    private var lastCountedAt: Int64 = 0
    private var failedStreamRounds = 0

    var needsPairing: Bool {
        failedStreamRounds >= Self.repairThreshold ||
            Set(deliveries.filter { !$0.passed }.map(\.digest)).count >= Self.repairThreshold
    }

    var digests: [Data] { deliveries.map(\.digest) }

    mutating func previouslyFailed(_ id: String, digest: Data, in stream: UUID, at now: Int64, passed: Bool = false) -> Bool {
        guard deliveries.contains(where: { $0.digest == digest }) else { return false }
        record(id, digest: digest, in: stream, at: now, passed: passed)
        return true
    }

    mutating func record(_ id: String, digest: Data, in stream: UUID, at now: Int64, passed: Bool = false) {
        let delivery = Delivery(id: id, digest: digest, stream: stream, passed: passed)
        if let index = deliveries.firstIndex(where: { $0.id == id }) {
            deliveries[index] = delivery
        } else {
            deliveries.append(delivery)
            if deliveries.count > Self.capacity { deliveries.removeFirst() }
        }
        // The link worked after a passed row, so seeing it again is not a new failure.
        guard !passed else { return }
        if failedStreamRounds < Self.repairThreshold, lastCountedStream != stream,
           lastCountedStream == nil || now - lastCountedAt >= Self.minimumRetryInterval {
            lastCountedStream = stream
            lastCountedAt = now
            failedStreamRounds += 1
        }
    }

    func superseded(in stream: UUID, skipped: UInt64) -> [String] {
        // The relay emits each link's accepted rows in order, and the linked
        // sender drains its sealed outbox in counter order. A forward receipt
        // can supersede only earlier deliveries seen on this same stream, and
        // only when its authenticated gap accounts for that entire batch. A lost
        // send response can queue the same bytes twice, which uses one counter.
        // Passed rows came before an earlier receipt, so this gap says nothing
        // about them: they neither use its counters nor get discarded by it.
        let preceding = deliveries.filter { $0.stream == stream && !$0.passed }
        guard skipped >= UInt64(Set(preceding.map(\.digest)).count) else { return [] }
        return preceding.map(\.id)
    }
}

/// Persist explicit queue discards separately from authenticated receipts so
/// an acknowledgement lost at disconnect can be retried after relaunch.
struct NativeDeviceLinkReceiveRecovery: Codable, Equatable {
    var needsPairing = false
    var discardedIDs: [String] = []
    /// Unreadable bytes an authenticated frame has moved past. This never permits
    /// an acknowledgement; it only keeps old rows from counting as new failures.
    var passedDigests: [Data]?

    func hasPassed(_ digest: Data) -> Bool { passedDigests?.contains(digest) == true }

    mutating func progressed(discarding ids: [String], failed digests: [Data]) {
        needsPairing = false
        discardedIDs = Array((discardedIDs + ids).suffix(64))
        guard !digests.isEmpty else { return }
        var passed = (passedDigests ?? []).filter { !digests.contains($0) }
        for digest in digests where !passed.contains(digest) { passed.append(digest) }
        passedDigests = Array(passed.suffix(64))
    }
}

enum NativeDeviceLinkEnvelope {
    enum Opened: Equatable, Sendable {
        case message(NativeDeviceLinkBody)
        case startExpired(runId: String)
        case stale
    }

    struct ForwardOpened: Sendable {
        let counter: UInt64
        let opened: Opened
    }

    static let maximumCounterGap: UInt64 = 64

    static func seal(_ body: NativeDeviceLinkBody, counter: UInt64, timestamp: Int64,
                     material: NativeDeviceLinkMaterial) throws -> String {
        guard counter > 0 else { throw NativeDeviceLinkWireError.invalidEnvelope }
        try NativeDeviceLinkWire.requireTimestamp(timestamp)
        try validate(material)
        let plaintext = try Data("{\"counter\":\"\(counter)\",\"timestamp\":\(timestamp),\"body\":\(body.json())}".utf8)
        let sealed = try ChaChaPoly.seal(plaintext, using: SymmetricKey(data: material.sendKey),
                                         nonce: nonce(counter), authenticating: associatedData(material, sending: true))
        return NativeDeviceLinkCrypto.base64url(sealed.ciphertext + sealed.tag)
    }

    /// Changes a sealed message and keeps its number and time. Only for one that never left this Mac:
    /// the same number must never protect two texts that others can see.
    static func rewrite(_ frame: String, counter: UInt64, material: NativeDeviceLinkMaterial,
                        _ change: (NativeDeviceLinkBody) -> NativeDeviceLinkBody?) throws -> String? {
        try validate(material)
        let bytes = try NativeDeviceLinkCrypto.decodeBase64url(frame)
        guard counter > 0, bytes.count > 16 else { throw NativeDeviceLinkWireError.invalidEnvelope }
        let box = try ChaChaPoly.SealedBox(nonce: nonce(counter), ciphertext: bytes.dropLast(16), tag: bytes.suffix(16))
        let object = try NativeDeviceLinkWire.parseObject(
            ChaChaPoly.open(box, using: SymmetricKey(data: material.sendKey),
                            authenticating: associatedData(material, sending: true)))
        guard let body = change(try NativeDeviceLinkBody.parse(object["body"])) else { return nil }
        return try seal(body, counter: counter, timestamp: NativeDeviceLinkWire.timestamp(object["timestamp"]),
                        material: material)
    }

    /// Authenticated frames occupy their counters even when discarded for age.
    /// An expired Start exposes only the run ID for an encrypted rejection.
    static func open(_ frame: String, expectedCounter: UInt64, now: Int64,
                     material: NativeDeviceLinkMaterial) throws -> Opened {
        try open(frame, counters: expectedCounter...expectedCounter, now: now, material: material).opened
    }

    /// The wire format does not expose a counter. Try only the expected nonce
    /// and a fixed number of later nonces with the already-paired receive key.
    static func openForward(_ frame: String, expectedCounter: UInt64, now: Int64,
                            material: NativeDeviceLinkMaterial) throws -> ForwardOpened {
        guard expectedCounter < UInt64.max else { throw NativeDeviceLinkWireError.invalidEnvelope }
        let upper = expectedCounter + min(maximumCounterGap, UInt64.max - 1 - expectedCounter)
        return try open(frame, counters: expectedCounter...upper, now: now, material: material)
    }

    private static func open(_ frame: String, counters: ClosedRange<UInt64>, now: Int64,
                             material: NativeDeviceLinkMaterial) throws -> ForwardOpened {
        do {
            guard counters.lowerBound > 0 else { throw NativeDeviceLinkWireError.invalidEnvelope }
            try NativeDeviceLinkWire.requireTimestamp(now)
            try validate(material)
            let bytes = try NativeDeviceLinkCrypto.decodeBase64url(frame)
            guard bytes.count > 16 else { throw NativeDeviceLinkWireError.invalidEnvelope }
            let key = SymmetricKey(data: material.receiveKey)
            let associated = associatedData(material, sending: false)
            let ciphertext = bytes.dropLast(16), tag = bytes.suffix(16)
            for counter in counters {
                let sealed = try ChaChaPoly.SealedBox(nonce: nonce(counter), ciphertext: ciphertext, tag: tag)
                guard let plaintext = try? ChaChaPoly.open(sealed, using: key, authenticating: associated) else { continue }
                return .init(counter: counter, opened: try parse(plaintext, counter: counter, now: now))
            }
            throw NativeDeviceLinkWireError.invalidEnvelope
        } catch {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
    }

    private static func parse(_ plaintext: Data, counter: UInt64, now: Int64) throws -> Opened {
        let object = try NativeDeviceLinkWire.parseObject(plaintext)
        try NativeDeviceLinkWire.requireKeys(object, ["counter", "timestamp", "body"])
        guard (object["counter"] as? String) == String(counter) else { throw NativeDeviceLinkWireError.invalidEnvelope }
        let timestamp = try NativeDeviceLinkWire.timestamp(object["timestamp"])
        let body = try NativeDeviceLinkBody.parse(object["body"])
        let age = now - timestamp
        switch body {
        case .start(let runID, _, _, _, _, _), .startInChat(let runID, _, _, _, _, _, _),
             .startProjectless(let runID, _, _, _, _, _):
            if age > 30_000 || age < -5_000 { return .startExpired(runId: runID) }
        default: break
        }
        return age > 120_000 || age < -30_000 ? .stale : .message(body)
    }

    private static func validate(_ material: NativeDeviceLinkMaterial) throws {
        guard material.sendKey.count == 32, material.receiveKey.count == 32,
              material.sendKey != material.receiveKey else { throw NativeDeviceLinkWireError.invalidEnvelope }
        try NativeDeviceLinkCrypto.validate(origin: material.origin, accountBinding: material.accountBinding,
                                            offerId: material.linkId)
        _ = try NativeDeviceLinkCrypto.decodeBase64url(material.localPublicKey, expectedLength: 32)
        _ = try NativeDeviceLinkCrypto.decodeBase64url(material.peerPublicKey, expectedLength: 32)
    }

    private static func nonce(_ counter: UInt64) throws -> ChaChaPoly.Nonce {
        var value = counter.bigEndian
        var bytes = Data(repeating: 0, count: 4)
        withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    private static func associatedData(_ material: NativeDeviceLinkMaterial, sending: Bool) -> Data {
        let keys = sending ? [material.localPublicKey, material.peerPublicKey] : [material.peerPublicKey, material.localPublicKey]
        let fields = ["fusion-device-link-envelope-v1", material.origin, material.accountBinding, material.linkId] + keys
        return Data(("[" + fields.map(NativeDeviceLinkWire.quoted).joined(separator: ",") + "]").utf8)
    }
}

@MainActor final class NativeDeviceLinkPairing {
    struct Display: Equatable, Sendable {
        let qrPayload: String
        let identityQRPayload: String?
        let code: String
        let offerId: String
        let expiresAt: Int64
    }

    enum Step: Equatable, Sendable {
        case send(frame: String)
        case words([String])
        case completed(frame: String, material: NativeDeviceLinkMaterial)
        case waiting
    }

    private struct Offer {
        let origin: String
        let accountBinding: String
        let id: String
        let expiresAt: Int64
        let key: Curve25519.KeyAgreement.PrivateKey

        var publicKey: String { NativeDeviceLinkCrypto.base64url(key.publicKey.rawRepresentation) }
    }

    private struct Comparison {
        let phoneKey: String
        let phoneIdentity: String?
        let includesComputerIdentity: Bool
        let transcript: Data
        let root: SymmetricKey
        var localApproved = false
        var phoneApproved = false
    }

    private enum State {
        case offered(qrSecret: Data, identityQRSecret: Data?, code: Data)
        case committed(code: Data, commitment: Data, deviceNonce: Data, includesComputerIdentity: Bool)
        case comparing(code: Data, comparison: Comparison)

        var admitted: Bool {
            switch self {
            case .offered: false
            case .committed, .comparing: true
            }
        }
    }

    private let identity: Curve25519.KeyAgreement.PrivateKey
    private let sample: (Int) throws -> Data
    private let makeOfferKey: () -> Curve25519.KeyAgreement.PrivateKey
    private var offer: Offer?
    private var state: State?
    private var issuedIDs: Set<String> = []
    private(set) var failureCount = 0
    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    private(set) var rejectedTypedCode = false
    #endif

    var activeOfferID: String? { offer?.id }
    var hasAdmittedAttempt: Bool { state?.admitted == true }
    var isLocked: Bool { failureCount >= 5 }

    nonisolated static func newIdentity() -> Data { Curve25519.KeyAgreement.PrivateKey().rawRepresentation }

    init(identity: Data, randomBytes: @escaping (Int) throws -> Data = NativeDeviceLinkCrypto.randomBytes,
         makeOfferKey: @escaping () -> Curve25519.KeyAgreement.PrivateKey = { .init() }) throws {
        self.identity = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: identity)
        self.sample = randomBytes
        self.makeOfferKey = makeOfferKey
    }

    func begin(origin: String, accountBinding: String, offerId: String, expiresAt: Int64, now: Int64,
               includeComputerIdentityQR: Bool = false, typedCode: String? = nil) throws -> Display {
        try NativeDeviceLinkCrypto.validate(origin: origin, accountBinding: accountBinding, offerId: offerId)
        try NativeDeviceLinkWire.requireTimestamp(now)
        try NativeDeviceLinkWire.requireTimestamp(expiresAt)
        let deadline = min(expiresAt, now + 300_000)
        guard state == nil, !isLocked, deadline > now, !issuedIDs.contains(offerId) else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        let qrSecret = try random(16)
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
        let code: Data
        if let typedCode {
            guard typedCode.utf8.count == 6, typedCode.utf8.allSatisfy(alphabet.contains) else {
                throw NativeDeviceLinkWireError.invalidPairing
            }
            code = Data(typedCode.utf8)
        } else {
            code = try Data(random(6).map { alphabet[Int($0 & 31)] })
        }
        let identityQRSecret = includeComputerIdentityQR ? try random(16) : nil
        guard identityQRSecret != qrSecret else { throw NativeDeviceLinkWireError.invalidPairing }
        let offer = Offer(origin: origin, accountBinding: accountBinding, id: offerId,
                          expiresAt: deadline, key: makeOfferKey())
        let fields: [String: Any] = [
            "version": 1, "mode": "qr", "origin": origin, "offerId": offerId,
            "devicePublicKey": offer.publicKey, "secret": NativeDeviceLinkCrypto.base64url(qrSecret)
        ]
        let qr = try Self.encodeQR(fields)
        let identityQR = try identityQRSecret.map { secret in
            var fields = fields
            fields["secret"] = NativeDeviceLinkCrypto.base64url(secret)
            fields["computerIdentity"] = computerIdentity
            return try Self.encodeQR(fields)
        }
        issuedIDs.insert(offerId)
        self.offer = offer
        state = .offered(qrSecret: qrSecret, identityQRSecret: identityQRSecret, code: code)
        return Display(qrPayload: qr, identityQRPayload: identityQR, code: String(decoding: code, as: UTF8.self),
                       offerId: offerId, expiresAt: deadline)
    }

    func receive(_ frame: String, offerId: String, now: Int64) throws -> Step {
        #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
        rejectedTypedCode = false
        #endif
        guard let offer, let state, offer.id == offerId, !expire(now: now) else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        do {
            let bytes = try NativeDeviceLinkCrypto.decodeBase64url(frame, limit: 4096)
            let fields = try NativeDeviceLinkWire.parseObject(bytes)
            guard fields["offerId"] as? String == offer.id else { throw NativeDeviceLinkWireError.invalidPairing }
            switch state {
            case .offered(let qrSecret, let identityQRSecret, let code):
                if fields["type"] as? String == "qr-phone-proof" {
                    return try acceptQR(fields, offer: offer, secret: qrSecret, identitySecret: identityQRSecret)
                }
                try require(fields, type: "typed-commit", extras: ["commitment"], optional: ["acceptComputerIdentity"])
                let commitment = try decodedField("commitment", length: 32, in: fields)
                let includesComputerIdentity: Bool
                if let option = fields["acceptComputerIdentity"] {
                    guard try NativeDeviceLinkWire.boolean(option) else { throw NativeDeviceLinkWireError.invalidPairing }
                    includesComputerIdentity = true
                } else {
                    includesComputerIdentity = false
                }
                let deviceNonce = try random(32)
                self.state = .committed(code: code, commitment: commitment, deviceNonce: deviceNonce,
                                        includesComputerIdentity: includesComputerIdentity)
                var reply = ["devicePublicKey": offer.publicKey, "deviceNonce": NativeDeviceLinkCrypto.base64url(deviceNonce)]
                if includesComputerIdentity { reply["computerIdentity"] = computerIdentity }
                return try .send(frame: encode(type: "typed-frozen-key", offer: offer, fields: reply))
            case .committed(let code, let commitment, let deviceNonce, let includesComputerIdentity):
                try require(fields, type: "typed-reveal", extras: ["phonePublicKey", "nonce"], optional: ["phoneIdentity"])
                let peer = try decodedField("phonePublicKey", length: 32, in: fields)
                let nonce = try decodedField("nonce", length: 32, in: fields)
                let phoneIdentity = try optionalIdentity(in: fields)
                let actual = NativeDeviceLinkCrypto.typedCommitment(origin: offer.origin,
                    accountBinding: offer.accountBinding, offerId: offer.id, phoneKey: peer,
                    phoneNonce: nonce, phoneIdentity: phoneIdentity?.bytes)
                guard commitment == actual else {
                    throw phoneIdentity != nil ? NativeDeviceLinkWireError.invalidIdentity : NativeDeviceLinkWireError.invalidPairing
                }
                let transcript = transcript(offer, mode: "typed", phoneKey: peer,
                                            typedFields: [nonce, commitment, deviceNonce],
                                            phoneIdentity: phoneIdentity?.bytes, includesComputerIdentity: includesComputerIdentity)
                let root = try pairingRoot(offer, phoneKey: peer, transcript: transcript, qrSecret: nil,
                                           phoneIdentity: phoneIdentity?.bytes, includesComputerIdentity: includesComputerIdentity)
                let comparison = Comparison(phoneKey: NativeDeviceLinkCrypto.base64url(peer),
                                            phoneIdentity: phoneIdentity?.text,
                                            includesComputerIdentity: includesComputerIdentity,
                                            transcript: transcript, root: root)
                self.state = .comparing(code: code, comparison: comparison)
                return .words(NativeDeviceLinkCrypto.comparisonWords(transcript))
            case .comparing(let code, var comparison):
                if fields["type"] as? String == "typed-phone-rejection" {
                    try require(fields, type: "typed-phone-rejection", extras: ["mac"])
                    let mac = try decodedField("mac", length: 32, in: fields)
                    guard NativeDeviceLinkCrypto.verify(mac, root: comparison.root, transcript: comparison.transcript,
                                                       role: "typed-phone-rejected") else {
                        throw NativeDeviceLinkWireError.invalidPairing
                    }
                    throw NativeDeviceLinkWireError.invalidPairing
                }
                guard !comparison.phoneApproved else { throw NativeDeviceLinkWireError.invalidPairing }
                try require(fields, type: "typed-phone-approval", extras: ["nonce", "ciphertext", "tag"])
                let receivedCode: Data
                do {
                    receivedCode = try openApproval(fields, comparison: comparison)
                } catch {
                    throw comparison.phoneIdentity != nil || comparison.includesComputerIdentity
                        ? NativeDeviceLinkWireError.invalidIdentity
                        : NativeDeviceLinkWireError.invalidPairing
                }
                guard NativeDeviceLinkCrypto.equalCode(receivedCode, code, root: comparison.root) else {
                    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
                    rejectedTypedCode = true
                    #endif
                    throw NativeDeviceLinkWireError.invalidPairing
                }
                comparison.phoneApproved = true
                self.state = .comparing(code: code, comparison: comparison)
                return try completeComparison(comparison, offer: offer)
            }
        } catch NativeDeviceLinkWireError.invalidIdentity {
            fail()
            throw NativeDeviceLinkWireError.invalidIdentity
        } catch {
            fail()
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    func approveWords(now: Int64) throws -> Step {
        guard let offer, case .comparing(let code, var comparison) = state, !comparison.localApproved,
              !expire(now: now) else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
        comparison.localApproved = true
        state = .comparing(code: code, comparison: comparison)
        do {
            return try completeComparison(comparison, offer: offer)
        } catch NativeDeviceLinkWireError.invalidIdentity {
            fail()
            throw NativeDeviceLinkWireError.invalidIdentity
        } catch {
            fail()
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    func rejectWords(now: Int64) throws {
        guard case .comparing = state, !expire(now: now) else { throw NativeDeviceLinkWireError.invalidPairing }
        fail()
    }

    @discardableResult
    func expire(now: Int64) -> Bool {
        guard let offer, offer.expiresAt <= now else { return false }
        cancel()
        return true
    }

    func cancel() {
        if state?.admitted == true { failureCount += 1 }
        clear()
    }

    func resetFailures() {
        clear()
        failureCount = 0
    }

    private var computerIdentity: String { NativeDeviceLinkCrypto.base64url(identity.publicKey.rawRepresentation) }

    private static func encodeQR(_ fields: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private func acceptQR(_ fields: [String: Any], offer: Offer, secret: Data, identitySecret: Data?) throws -> Step {
        try require(fields, type: "qr-phone-proof", extras: ["phonePublicKey", "mac"],
                    optional: ["phoneIdentity", "computerIdentity"])
        let peer = try decodedField("phonePublicKey", length: 32, in: fields)
        let mac = try decodedField("mac", length: 32, in: fields)
        let phoneIdentity = try optionalIdentity(in: fields)
        let includesComputerIdentity = fields["computerIdentity"] != nil
        let selectedSecret: Data
        if includesComputerIdentity {
            guard fields["computerIdentity"] as? String == computerIdentity, let identitySecret else {
                throw NativeDeviceLinkWireError.invalidIdentity
            }
            selectedSecret = identitySecret
        } else {
            selectedSecret = secret
        }
        let transcript = transcript(offer, mode: "qr", phoneKey: peer,
                                    phoneIdentity: phoneIdentity?.bytes, includesComputerIdentity: includesComputerIdentity)
        let root = try pairingRoot(offer, phoneKey: peer, transcript: transcript, qrSecret: selectedSecret,
                                   phoneIdentity: phoneIdentity?.bytes, includesComputerIdentity: includesComputerIdentity)
        guard NativeDeviceLinkCrypto.verify(mac, root: root, transcript: transcript, role: "qr-phone-confirmation") else {
            throw phoneIdentity != nil || includesComputerIdentity
                ? NativeDeviceLinkWireError.invalidIdentity : NativeDeviceLinkWireError.invalidPairing
        }
        return try complete(offer: offer, comparison: Comparison(phoneKey: NativeDeviceLinkCrypto.base64url(peer),
                            phoneIdentity: phoneIdentity?.text, includesComputerIdentity: includesComputerIdentity,
                            transcript: transcript, root: root), proofType: "qr-device-proof", role: "qr-device-confirmation")
    }

    private func pairingRoot(_ offer: Offer, phoneKey: Data, transcript: Data, qrSecret: Data?,
                             phoneIdentity: Data?, includesComputerIdentity: Bool) throws -> SymmetricKey {
        var phoneShared: Data?
        var computerShared: Data?
        defer {
            if let count = phoneShared?.count { phoneShared?.resetBytes(in: 0..<count) }
            if let count = computerShared?.count { computerShared?.resetBytes(in: 0..<count) }
        }
        phoneShared = try phoneIdentity.map {
            try NativeDeviceLinkCrypto.identitySharedSecret(identity: offer.key, peerKey: $0)
        }
        if includesComputerIdentity {
            computerShared = try NativeDeviceLinkCrypto.identitySharedSecret(identity: identity, peerKey: phoneKey)
        }
        return try NativeDeviceLinkCrypto.root(identity: offer.key, phoneKey: phoneKey, transcript: transcript,
                                              qrSecret: qrSecret, identityShared: phoneShared,
                                              computerIdentityShared: computerShared)
    }

    private func openApproval(_ fields: [String: Any], comparison: Comparison) throws -> Data {
        let envelope = try ChaChaPoly.SealedBox(
            nonce: ChaChaPoly.Nonce(data: decodedField("nonce", length: 12, in: fields)),
            ciphertext: decodedField("ciphertext", length: 6, in: fields),
            tag: decodedField("tag", length: 16, in: fields)
        )
        let key = NativeDeviceLinkCrypto.key(root: comparison.root, transcript: comparison.transcript,
                                             role: "typed-phone-approval-aead")
        let aad = NativeDeviceLinkCrypto.framed(
            [NativeDeviceLinkCrypto.domain, "typed-phone-approval"].map(NativeDeviceLinkCrypto.utf8)
            + [comparison.transcript])
        return try ChaChaPoly.open(envelope, using: key, authenticating: aad)
    }

    private func completeComparison(_ comparison: Comparison, offer: Offer) throws -> Step {
        guard comparison.localApproved, comparison.phoneApproved else { return .waiting }
        return try complete(offer: offer, comparison: comparison, proofType: "typed-device-proof", role: "typed-device-approved")
    }

    private func complete(offer: Offer, comparison: Comparison, proofType: String, role: String) throws -> Step {
        let mac = NativeDeviceLinkCrypto.proof(root: comparison.root, transcript: comparison.transcript, role: role)
        let frame = try encode(type: proofType, offer: offer, fields: ["mac": NativeDeviceLinkCrypto.base64url(mac)])
        func keyBytes(_ role: String) -> Data {
            let key = NativeDeviceLinkCrypto.key(root: comparison.root, transcript: comparison.transcript, role: role)
            return key.withUnsafeBytes { Data($0) }
        }
        let material = NativeDeviceLinkMaterial(origin: offer.origin, accountBinding: offer.accountBinding,
                                               linkId: offer.id, localPublicKey: offer.publicKey, peerPublicKey: comparison.phoneKey,
                                               peerIdentity: comparison.phoneIdentity,
                                               sendKey: keyBytes("device-to-phone"), receiveKey: keyBytes("phone-to-device"))
        clear()
        return .completed(frame: frame, material: material)
    }

    private func transcript(_ offer: Offer, mode: String, phoneKey: Data, typedFields: [Data] = [],
                            phoneIdentity: Data? = nil, includesComputerIdentity: Bool) -> Data {
        NativeDeviceLinkCrypto.transcript(mode: mode, origin: offer.origin, accountBinding: offer.accountBinding,
                                         offerId: offer.id, deviceKey: offer.key.publicKey.rawRepresentation,
                                         phoneKey: phoneKey, typedFields: typedFields, phoneIdentity: phoneIdentity,
                                         computerIdentity: includesComputerIdentity ? identity.publicKey.rawRepresentation : nil)
    }

    private func encode(type: String, offer: Offer, fields: [String: String]) throws -> String {
        var message = fields
        message["type"] = type
        message["offerId"] = offer.id
        return try NativeDeviceLinkCrypto.base64url(JSONSerialization.data(withJSONObject: message, options: [.sortedKeys]))
    }

    private func require(_ fields: [String: Any], type: String, extras: Set<String>, optional: Set<String> = []) throws {
        let required = extras.union(["type", "offerId"])
        let present = Set(fields.keys)
        guard required.isSubset(of: present), present.isSubset(of: required.union(optional)),
              fields["type"] as? String == type else {
            throw NativeDeviceLinkWireError.invalidPairing
        }
    }

    private func optionalIdentity(in fields: [String: Any]) throws -> (text: String, bytes: Data)? {
        guard let raw = fields["phoneIdentity"] else { return nil }
        guard let text = raw as? String,
              let bytes = try? NativeDeviceLinkCrypto.decodeBase64url(text, expectedLength: 32) else {
            throw NativeDeviceLinkWireError.invalidIdentity
        }
        return (text, bytes)
    }

    private func decodedField(_ field: String, length: Int, in fields: [String: Any]) throws -> Data {
        guard let value = fields[field] as? String else { throw NativeDeviceLinkWireError.invalidPairing }
        return try NativeDeviceLinkCrypto.decodeBase64url(value, expectedLength: length)
    }

    private func random(_ count: Int) throws -> Data {
        let bytes = try sample(count)
        guard bytes.count == count else { throw NativeDeviceLinkWireError.invalidPairing }
        return bytes
    }

    private func fail() {
        failureCount += 1
        clear()
    }

    private func clear() {
        offer = nil
        state = nil
    }
}
