import CoreFoundation
import CryptoKit
import Foundation
import FusionCore

struct NativeDeviceLinkBinding: Equatable, Sendable {
    let issuer: NativeIssuer
    let sessionID: UUID
    let accountBinding: String
}

struct NativeDeviceLinkOffer: Equatable, Sendable {
    let linkID: String
    let accountBinding: String
    let expiresAt: Date
}

struct NativeDeviceLinkRelayLink: Equatable, Sendable {
    let linkID: String
    let createdAt: Date
}

enum NativeDeviceLinkEvent: Equatable, Sendable {
    case ready
    case presence(linkID: String, connected: Bool)
    // Local notification when the shared stream reopens.
    case presenceReset
    case claimed(id: String, linkID: String)
    case linked(id: String, linkID: String)
    case revoked(id: String, linkID: String)
    case frame(id: String, linkID: String, frame: String)
}

enum NativeDeviceLinkAuthorizationError: Error, Equatable, LocalizedError, Sendable {
    case sessionUnavailable, unavailable, cancelled, consentNotGranted

    var errorDescription: String? {
        switch self {
        case .sessionUnavailable: "Reconnect your account to allow linked phones."
        case .unavailable: "This server does not offer device linking."
        case .cancelled: "Permission to link phones was cancelled."
        case .consentNotGranted: "Permission to link phones was unavailable. Check your account and try again."
        }
    }
}

enum NativeDeviceLinkRelayError: Error, Equatable, LocalizedError, Sendable {
    enum Code: String, Sendable {
        case invalidLink = "invalid_device_link"
        case invalidRequest = "invalid_request"
        case accessDenied = "access_denied"
        case disabled = "device_link_disabled"
        case unavailable = "device_link_unavailable"
        case macFallbackUnavailable = "mac_fallback_unavailable"
        case streamRequired = "device_link_stream_required"
        case streamActive = "device_link_stream_active"
        case revoked = "device_link_revoked"
        case protocolUnsupported = "unsupported_protocol"
        case limit = "device_link_limit"
        case backendUnavailable = "backend_unavailable"
    }

    case http(status: Int, code: Code?)
    case invalidResponse, sessionUnavailable, streamInterrupted, transportUnavailable

    var errorDescription: String? {
        switch self {
        case .http(401, _), .http(403, _), .sessionUnavailable: "Reconnect your account to use linked phones."
        case .http(404, .disabled): "This server has turned off device linking."
        case .http(410, .revoked): "This phone link was removed."
        case .http(426, _): "Update Fusion to use this device-link relay."
        case .http(429, _): "The device-link relay is busy. Try again shortly."
        case .http(503, _), .streamInterrupted, .transportUnavailable: "The device-link relay is temporarily unavailable."
        case .invalidResponse, .http: "The relay could not complete this device-link request."
        }
    }

    static func refusal(status: Int, data: Data) -> Self {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        let code = (error?["code"] as? String).flatMap(Code.init(rawValue:))
        return .http(status: status, code: code)
    }
}

protocol NativeDeviceLinkRelaying: Sendable {
    var binding: NativeDeviceLinkBinding { get }
    var supportsMacPeers: Bool { get }
    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws
    func offer() async throws -> NativeDeviceLinkOffer
    func offers() async throws -> [NativeDeviceLinkOffer]
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    func offerMacPeer() async throws -> NativeDeviceLinkOffer
    func macPeerOffers() async throws -> [NativeDeviceLinkOffer]
#endif
    func claim(linkID: String) async throws -> NativeDeviceLinkOffer
    func links() async throws -> [NativeDeviceLinkRelayLink]
    func accountLinks() async throws -> [NativeDeviceLinkRelayLink]
    func send(linkID: String, frame: String) async throws
    func confirm(linkID: String) async throws -> Bool
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws
    func acknowledge(id: String) async throws
    func revoke(linkID: String) async throws
}

extension NativeDeviceLinkRelaying {
    var supportsMacPeers: Bool { false }
#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    func offerMacPeer() async throws -> NativeDeviceLinkOffer {
        throw NativeDeviceLinkRelayError.http(status: 426, code: .protocolUnsupported)
    }
    func macPeerOffers() async throws -> [NativeDeviceLinkOffer] {
        throw NativeDeviceLinkRelayError.http(status: 426, code: .protocolUnsupported)
    }
#endif
    func offers() async throws -> [NativeDeviceLinkOffer] {
        throw NativeDeviceLinkRelayError.http(status: 426, code: .protocolUnsupported)
    }
    func claim(linkID: String) async throws -> NativeDeviceLinkOffer {
        throw NativeDeviceLinkRelayError.http(status: 426, code: .protocolUnsupported)
    }
    func accountLinks() async throws -> [NativeDeviceLinkRelayLink] { try await links() }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {
        throw NativeDeviceLinkRelayError.http(status: 426, code: .protocolUnsupported)
    }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws {
        guard role == "desktop" else {
            throw NativeDeviceLinkRelayError.http(status: 426, code: .protocolUnsupported)
        }
        try await attach(linkID: linkID, identity: identity)
    }
}

/// Session-bound transport. A delivery callback completes before the next event
/// is read, and acknowledgement is always an explicit endpoint decision.
struct NativeDeviceLinkRelay: NativeDeviceLinkRelaying {
    private static let route = "/api/native/v1/device-link"
    private static let maximumReplyBytes = 16_384
    let binding: NativeDeviceLinkBinding
    private let grant: NativeSessionGrant
    private let transport: any NativeHTTPTransport
    private let authorize: @Sendable () throws -> Void
    private let now: @Sendable () -> Date
    private let sessionRejected: @Sendable () async -> Void
    private var wireIssuer: NativeIssuer
    private let supportsPresence: Bool
    let supportsMacPeers: Bool
    private let streamConfiguration: @Sendable () -> URLSessionConfiguration
    private let presenceRefusal = PresenceRefusal()

    /// Kept until the next handshake, so a server that refuses is not asked again every minute.
    private final class PresenceRefusal: @unchecked Sendable {
        private let lock = NSLock()
        private var refused = false
        var isRefused: Bool { lock.withLock { refused } }
        func record() { lock.withLock { refused = true } }
    }
    private struct PresenceRefused: Error {}

    var streamAction: String { supportsPresence ? "stream-presence" : "stream" }

    init(grant: NativeSessionGrant, transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(),
         authorize: @escaping @Sendable () throws -> Void, now: @escaping @Sendable () -> Date = { Date() },
         supportsPresence: Bool = false, supportsMacPeers: Bool = false,
         streamConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
         sessionRejected: @escaping @Sendable () async -> Void = {}) {
        self.grant = grant
        self.streamConfiguration = streamConfiguration
        self.supportsPresence = supportsPresence
        self.supportsMacPeers = supportsMacPeers
        self.transport = transport
        self.authorize = authorize
        self.now = now
        self.sessionRejected = sessionRejected
        let issuer = grant.session.issuer
        wireIssuer = issuer
        binding = NativeDeviceLinkBinding(issuer: issuer, sessionID: grant.session.sessionId,
                                          accountBinding: Self.accountBinding(for: grant.session))
    }

    static func accountBinding(for session: NativeSession) -> String {
        accountBinding(for: session.key)
    }

    static func accountBinding(for account: NativeAccountKey) -> String {
        let issuer = account.issuer
#if FUSION_QA_DEVICE_LINK
        let hashIssuer = issuer == NativeDeviceLinkQA.issuer ? NativeDeviceLinkQA.accountBindingIssuer : issuer.rawValue
#else
        let hashIssuer = issuer.rawValue
#endif
        let input = Data("fusion-device-link-account-v1\0\(hashIssuer)\0\(account.ownerId)".utf8)
        return "fdla1_" + DeviceLinkRelayWire.base64URL(Data(SHA256.hash(data: input)))
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    /// The pinned reference uses a synthetic HTTPS identity in transcripts but
    /// moves the resulting requests only over its local test socket.
    init(fixtureGrant: NativeSessionGrant) throws {
        guard fixtureGrant.session.issuer.rawValue == "https://fusion-device-link-fixture.example.test",
              fixtureGrant.session.hasDeviceLinkConsent else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        self.init(grant: fixtureGrant, authorize: {})
        wireIssuer = try NativeIssuer("http://127.0.0.1:3410")
    }
#endif

    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        if supportsPresence, !presenceRefusal.isRefused {
            do { return try await receive(presence: true, event) }
            catch is PresenceRefused { presenceRefusal.record() }
        }
        try await receive(presence: false, event)
    }

    private func receive(presence: Bool,
                         _ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        try checkAuthorization()
        let request = makeRequest(action: presence ? "stream-presence" : "stream", accept: "text/event-stream")
#if FUSION_QA_DEVICE_LINK
        let config = CookieFreeNativeHTTPTransport.makeConfiguration(from: NativeDeviceLinkQA.sessionConfiguration(),
                                                                    requestTimeout: 25, resourceTimeout: 75)
#else
        let config = CookieFreeNativeHTTPTransport.makeConfiguration(from: streamConfiguration(), requestTimeout: 25,
                                                                    resourceTimeout: 75)
#endif
        let session = URLSession(configuration: config, delegate: NativeHostedNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do { (bytes, response) = try await session.bytes(for: request) }
        catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw NativeDeviceLinkRelayError.transportUnavailable
        }
        defer { bytes.task.cancel() }
        try checkAuthorization()
        guard let response = response as? HTTPURLResponse, response.url == request.url else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        // A server can announce presence and still not know the request. The plain stream then opens at once.
        if presence, [400, 404, 405, 501].contains(response.statusCode) { throw PresenceRefused() }
        if response.statusCode == 401 { await sessionRejected() }
        guard response.statusCode == 200 else {
            if response.mimeType?.lowercased() == "application/json" {
                var data = Data()
                for try await byte in bytes {
                    guard data.count < Self.maximumReplyBytes else { break }
                    data.append(byte)
                }
                throw NativeDeviceLinkRelayError.refusal(status: response.statusCode, data: data)
            }
            throw NativeDeviceLinkRelayError.http(status: response.statusCode, code: nil)
        }
        guard response.mimeType?.lowercased() == "text/event-stream",
              response.value(forHTTPHeaderField: "Cache-Control")?.lowercased() == "no-store" else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        var decoder = NativeDeviceLinkSSEDecoder(supportsPresence: presence)
        var framer = NativeHostedSSEByteFramer(maximumRecordBytes: 100_000)
        for try await byte in bytes {
            if let line = try framer.accept(byte), let value = try decoder.receive(line) {
                try checkAuthorization()
                try await event(value)
            }
        }
        try checkAuthorization()
        guard framer.isComplete, decoder.isComplete else { throw NativeDeviceLinkRelayError.streamInterrupted }
    }

    func offer() async throws -> NativeDeviceLinkOffer {
        try decodeOffer(await requestJSON(post: ["action": "offer"], status: 201))
    }

    func offers() async throws -> [NativeDeviceLinkOffer] { try await readOffers(action: "offers") }

#if DEBUG && !FUSION_RELEASE_BUILD
    func offerMacPeer() async throws -> NativeDeviceLinkOffer {
        guard supportsMacPeers else { throw NativeDeviceLinkRelayError.http(status: 426, code: .protocolUnsupported) }
        return try decodeOffer(await requestJSON(post: ["action": "offer", "peer": "macos"], status: 201))
    }

    func macPeerOffers() async throws -> [NativeDeviceLinkOffer] {
        guard supportsMacPeers else { throw NativeDeviceLinkRelayError.http(status: 426, code: .protocolUnsupported) }
        return try await readOffers(action: "mac-offers")
    }

#endif
    private func readOffers(action: String) async throws -> [NativeDeviceLinkOffer] {
        let fields = try await requestJSON(action: action, status: 200)
        guard Set(fields.keys) == ["offers"], let values = fields["offers"] as? [[String: Any]],
              values.count <= 3 else { throw NativeDeviceLinkRelayError.invalidResponse }
        return try values.map(decodeOffer)
    }

    func claim(linkID: String) async throws -> NativeDeviceLinkOffer {
        guard DeviceLinkRelayWire.validLink(linkID) else { throw NativeDeviceLinkRelayError.invalidResponse }
        return try decodeOffer(await requestJSON(post: ["action": "claim", "linkId": linkID], status: 200))
    }

    private func decodeOffer(_ fields: [String: Any]) throws -> NativeDeviceLinkOffer {
        guard Set(fields.keys) == ["linkId", "accountBinding", "expiresAt"],
              let linkID = fields["linkId"] as? String, DeviceLinkRelayWire.validLink(linkID),
              let relayBinding = fields["accountBinding"] as? String, relayBinding == binding.accountBinding,
              let expiresAt = DeviceLinkRelayWire.date(fields["expiresAt"]), expiresAt > now() else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        return NativeDeviceLinkOffer(linkID: linkID, accountBinding: relayBinding, expiresAt: expiresAt)
    }

    func links() async throws -> [NativeDeviceLinkRelayLink] { try await readLinks(action: "links") }

    func accountLinks() async throws -> [NativeDeviceLinkRelayLink] { try await readLinks(action: "account-links") }

    private func readLinks(action: String) async throws -> [NativeDeviceLinkRelayLink] {
        let fields = try await requestJSON(action: action, status: 200)
        guard Set(fields.keys) == ["links"], let links = fields["links"] as? [[String: Any]],
              links.count <= 32 else { throw NativeDeviceLinkRelayError.invalidResponse }
        let decoded = try links.map { row -> NativeDeviceLinkRelayLink in
            guard Set(row.keys) == ["linkId", "createdAt"], let linkID = row["linkId"] as? String,
                  DeviceLinkRelayWire.validLink(linkID), let createdAt = DeviceLinkRelayWire.date(row["createdAt"])
            else { throw NativeDeviceLinkRelayError.invalidResponse }
            return NativeDeviceLinkRelayLink(linkID: linkID, createdAt: createdAt)
        }
        guard Set(decoded.map(\.linkID)).count == decoded.count else { throw NativeDeviceLinkRelayError.invalidResponse }
        return decoded
    }

    func send(linkID: String, frame: String) async throws {
        guard DeviceLinkRelayWire.validLink(linkID), DeviceLinkRelayWire.validFrame(frame) else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        let fields = try await requestJSON(post: ["action": "send", "linkId": linkID, "frame": frame], status: 202)
        guard Set(fields.keys) == ["id"], DeviceLinkRelayWire.eventID(fields["id"]) != nil else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
    }

    func confirm(linkID: String) async throws -> Bool {
        let fields = try await linkStatus(action: "confirm", linkID: linkID, allowed: ["pending", "linked"])
        return fields == "linked"
    }

    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {
        try await attach(linkID: linkID, identity: identity, role: "desktop")
    }

    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws {
        guard DeviceLinkRelayWire.validLink(linkID), role == "desktop" || role == "phone" else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        let publicKey = DeviceLinkRelayWire.base64URL(identity.publicKey.rawRepresentation)
        let challenge = try await requestJSON(post: ["action": "attachment-challenge", "linkId": linkID,
                                                      "publicKey": publicKey], status: 200)
        if DeviceLinkRelayWire.attached(challenge) { return }
        guard Set(challenge.keys) == ["challengeId", "role", "expiresAt", "generation"],
              let challengeID = challenge["challengeId"] as? String, DeviceLinkRelayWire.validLink(challengeID),
              challenge["role"] as? String == role,
              let expiresAt = DeviceLinkRelayWire.safeInteger(challenge["expiresAt"]),
              let generation = DeviceLinkRelayWire.safeInteger(challenge["generation"]),
              Date(timeIntervalSince1970: Double(expiresAt) / 1_000) > now() else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        // Exact signed domain and field order; no trailing newline. The relay
        // cannot transplant this proof to another account, session, role or link.
        let transcript = (["fusion-device-link-attachment-v1", binding.issuer.rawValue,
                           binding.accountBinding, linkID, role, binding.sessionID.uuidString.lowercased(),
                           publicKey, challengeID, String(expiresAt), String(generation)]).joined(separator: "\n")
        try checkAuthorization()
        let signature = try identity.signature(for: Data(transcript.utf8))
        let completed = try await requestJSON(post: ["action": "attachment-complete", "linkId": linkID,
                                                      "challengeId": challengeID,
                                                      "signature": DeviceLinkRelayWire.base64URL(signature)], status: 200)
        guard DeviceLinkRelayWire.attached(completed) else { throw NativeDeviceLinkRelayError.invalidResponse }
    }

    func acknowledge(id: String) async throws {
        guard DeviceLinkRelayWire.eventID(id) != nil else { throw NativeDeviceLinkRelayError.invalidResponse }
        let fields = try await requestJSON(post: ["action": "ack", "id": id], status: 200)
        guard Set(fields.keys) == ["acknowledged"], let acknowledged = fields["acknowledged"] as? NSNumber,
              CFGetTypeID(acknowledged) == CFBooleanGetTypeID(), acknowledged.boolValue else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
    }

    func revoke(linkID: String) async throws {
        _ = try await linkStatus(action: "revoke", linkID: linkID, allowed: ["revoked"])
    }

    private func linkStatus(action: String, linkID: String, allowed: Set<String>) async throws -> String {
        guard DeviceLinkRelayWire.validLink(linkID) else { throw NativeDeviceLinkRelayError.invalidResponse }
        let fields = try await requestJSON(post: ["action": action, "linkId": linkID], status: 200)
        guard Set(fields.keys) == ["linkId", "status"], fields["linkId"] as? String == linkID,
              let status = fields["status"] as? String, allowed.contains(status) else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        return status
    }

    private func requestJSON(action: String? = nil, post: [String: String]? = nil,
                             status: Int) async throws -> [String: Any] {
        try checkAuthorization()
        var request = makeRequest(action: action, accept: "application/json")
        if let post {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: post, options: [.sortedKeys])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let response: NativeHTTPResult
        do { response = try await transport.send(request, maximumResponseBytes: Self.maximumReplyBytes) }
        catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw NativeDeviceLinkRelayError.transportUnavailable
        }
        try checkAuthorization()
        guard response.url == request.url, response.data.count <= Self.maximumReplyBytes else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        if response.statusCode == 401 { await sessionRejected() }
        guard response.statusCode == status else {
            throw NativeDeviceLinkRelayError.refusal(status: response.statusCode, data: response.data)
        }
        guard response.mimeType?.lowercased() == "application/json" else { throw NativeDeviceLinkRelayError.invalidResponse }
        return try DeviceLinkRelayWire.object(response.data)
    }

    private func checkAuthorization() throws {
        try Task.checkCancellation()
#if FUSION_QA_DEVICE_LINK
        guard grant.session.issuer == NativeDeviceLinkQA.issuer, wireIssuer == NativeDeviceLinkQA.issuer,
              grant.session.consentScopes == [.deviceLink] else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
#endif
        guard grant.session.hasDeviceLinkConsent, grant.session.expiresAt > now() else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        try authorize()
    }

    private func makeRequest(action: String?, accept: String) -> URLRequest {
        let suffix = action.map { "?action=" + $0 } ?? ""
        var request = URLRequest(url: wireIssuer.endpoint(Self.route + suffix),
                                 cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 25)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Native-Protocol")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.setValue("Bearer " + grant.accessToken.rawValue, forHTTPHeaderField: "Authorization")
        return request
    }
}

/// The relay emits a single JSON payload per SSE record. Limits on both bytes
/// and field counts also apply to records never dispatched to the endpoint.
struct NativeDeviceLinkSSEDecoder {
    private var eventName: String?
    private var payload: Data?
    private var ready = false
    private let supportsPresence: Bool

    init(supportsPresence: Bool = false) { self.supportsPresence = supportsPresence }

    var isComplete: Bool { ready && eventName == nil && payload == nil }

    mutating func receive(_ line: String) throws -> NativeDeviceLinkEvent? {
        if line.isEmpty {
            guard eventName != nil || payload != nil else { return nil }
            defer { eventName = nil; payload = nil }
            guard let eventName, let payload else { throw NativeDeviceLinkRelayError.invalidResponse }
            let fields = try DeviceLinkRelayWire.object(payload)
            if eventName == "ready" {
                guard !ready, fields.isEmpty else { throw NativeDeviceLinkRelayError.invalidResponse }
                ready = true
                return .ready
            }
            if eventName == "presence" {
                guard supportsPresence, ready, Set(fields.keys) == ["linkId", "connected"],
                      let linkID = fields["linkId"] as? String, DeviceLinkRelayWire.validLink(linkID),
                      let value = fields["connected"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                    throw NativeDeviceLinkRelayError.invalidResponse
                }
                return .presence(linkID: linkID, connected: value.boolValue)
            }
            let expected: Set<String> = eventName == "frame" ? ["id", "linkId", "frame"] : ["id", "linkId"]
            guard ready, Set(fields.keys) == expected, let id = DeviceLinkRelayWire.eventID(fields["id"]),
                  let linkID = fields["linkId"] as? String, DeviceLinkRelayWire.validLink(linkID) else {
                throw NativeDeviceLinkRelayError.invalidResponse
            }
            switch eventName {
            case "frame":
                guard let frame = fields["frame"] as? String, DeviceLinkRelayWire.validFrame(frame) else {
                    throw NativeDeviceLinkRelayError.invalidResponse
                }
                return .frame(id: id, linkID: linkID, frame: frame)
            case "claimed": return .claimed(id: id, linkID: linkID)
            case "linked": return .linked(id: id, linkID: linkID)
            case "revoked": return .revoked(id: id, linkID: linkID)
            default: throw NativeDeviceLinkRelayError.invalidResponse
            }
        }
        if line.hasPrefix(":") { return nil }
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw NativeDeviceLinkRelayError.invalidResponse }
        let value = parts[1].first == " " ? parts[1].dropFirst() : parts[1]
        switch parts[0] {
        case "event" where eventName == nil: eventName = String(value)
        case "data" where payload == nil: payload = Data(value.utf8)
        default: throw NativeDeviceLinkRelayError.invalidResponse
        }
        return nil
    }
}

private enum DeviceLinkRelayWire {
    static func attached(_ fields: [String: Any]) -> Bool {
        guard Set(fields.keys) == ["attached"], let value = fields["attached"] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    static func safeInteger(_ value: Any?) -> Int64? {
        try? NativeDeviceLinkWire.timestamp(value)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func validLink(_ value: String) -> Bool {
        NativeAuthValidation.isBase64URL(value, count: 32)
    }

    static func eventID(_ value: Any?) -> String? {
        guard let value = value as? String, let id = UUID(uuidString: value),
              id.uuidString.lowercased() == value else { return nil }
        return value
    }

    static func validFrame(_ value: String) -> Bool {
        let count = value.utf8.count
        guard (1...98_304).contains(count), NativeAuthValidation.isBase64URL(value, count: count),
              count % 4 != 1 else { return false }
        // The unused bits of a final partial base64 quartet must be zero.
        if count % 4 == 0 { return true }
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8
        guard let tail = value.utf8.last, let digit = alphabet.firstIndex(of: tail) else { return false }
        return alphabet.distance(from: alphabet.startIndex, to: digit) % (count % 4 == 2 ? 16 : 4) == 0
    }

    static func object(_ data: Data) throws -> [String: Any] {
        do {
            try StrictLocalJSONDocument.validate(data)
            guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NativeDeviceLinkRelayError.invalidResponse
            }
            return value
        } catch { throw NativeDeviceLinkRelayError.invalidResponse }
    }

    static func date(_ value: Any?) -> Date? {
        guard let value = value as? String, value.utf8.count == 24, value.hasSuffix("Z") else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let parsed = format.date(from: value), format.string(from: parsed) == value else { return nil }
        return parsed
    }
}
