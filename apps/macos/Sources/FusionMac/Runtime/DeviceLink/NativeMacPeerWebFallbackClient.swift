#if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
import CoreFoundation
import Foundation
import FusionCore

enum NativeMacPeerWebFallbackRole: String, Codable, Sendable {
    case host, guest
}

enum NativeMacPeerWebFallbackState: Equatable, Sendable {
    case pending(expiresAt: Date)
    case active, revoked
}

/// Both sides are relative to the authenticated Mac. Revisions are monotonic
/// compare-and-set inputs, never evidence that a frame was accepted or delivered.
struct NativeMacPeerWebPauseView: Equatable, Sendable {
    struct Side: Equatable, Sendable {
        let paused: Bool
        let revision: UInt64
    }
    let local: Side
    let peer: Side
}

enum NativeMacPeerWebPauseStatus: Equatable, Sendable {
    case pending(expiresAt: Date)
    case active(NativeMacPeerWebPauseView)
    case peerUnavailable(NativeMacPeerWebPauseView)
}

enum NativeMacPeerWebPauseWriteResult: Equatable, Sendable {
    case applied(NativeMacPeerWebPauseView)
    case conflict(NativeMacPeerWebPauseView)
    /// The snapshot is useful for reconciliation, but does not prove a write.
    case peerUnavailable(NativeMacPeerWebPauseView)
}

enum NativeMacPeerWebPauseError: Error, Equatable, LocalizedError, Sendable {
    case paused
    var errorDescription: String? { "Fusion Web is paused on one Mac." }
}

struct NativeMacPeerWebFallbackEvent: Equatable, Sendable {
    let id: String
    let linkID: String
    let frame: String
}

protocol NativeMacPeerWebFallbackRelaying: Sendable {
    var binding: NativeDeviceLinkBinding { get }
    var installationID: UUID { get }
    var isAdvertised: Bool { get }
    var supportsPause: Bool { get }
    func prepare(linkID: String, role: NativeMacPeerWebFallbackRole, ticket: String) async throws
        -> NativeMacPeerWebFallbackState
    func approve(linkID: String, hostTicket: String, guestTicket: String) async throws
        -> NativeMacPeerWebFallbackState
    func status(linkID: String) async throws -> NativeMacPeerWebFallbackState
    func pauseStatus(linkID: String) async throws -> NativeMacPeerWebPauseStatus
    func setPause(linkID: String, paused: Bool, expectedRevision: UInt64) async throws
        -> NativeMacPeerWebPauseWriteResult
    /// Returns the server's enqueue identifier. Only an authenticated peer can confirm delivery.
    func send(linkID: String, frame: String) async throws -> String
    func receive(linkID: String, waitMilliseconds: Int) async throws -> [NativeMacPeerWebFallbackEvent]
    func acknowledge(linkID: String, id: String) async throws
    func revoke(linkID: String) async throws
}

extension NativeMacPeerWebFallbackRelaying {
    var supportsPause: Bool { false }
    func pauseStatus(linkID: String) async throws -> NativeMacPeerWebPauseStatus {
        throw NativeDeviceLinkRelayError.transportUnavailable
    }
    func setPause(linkID: String, paused: Bool, expectedRevision: UInt64) async throws
        -> NativeMacPeerWebPauseWriteResult {
        throw NativeDeviceLinkRelayError.transportUnavailable
    }
}

/// The separate Web binding for an existing direct pair. This client owns no
/// consent, pairing state, background traffic, or Classic relay registration.
struct NativeMacPeerWebFallbackClient: NativeMacPeerWebFallbackRelaying {
    static let capability = "device-link-mac-fallback-v1"
    static let pauseCapability = "device-link-mac-fallback-pause-v1"
    private static let route = "/api/native/v1/device-link-fallback"
    private static let maximumReplyBytes = 528 * 1024
    private static let maximumWaitMilliseconds = 15_000
    private static let maximumRevision: UInt64 = 9_007_199_254_740_991

    private enum Action: String {
        case prepare, approve, status, setPause = "set_pause", send, receive, ack, revoke
    }

    let binding: NativeDeviceLinkBinding
    let installationID: UUID
    private let grant: NativeSessionGrant
    private let advertised: Bool
    var isAdvertised: Bool { advertised }
    let supportsPause: Bool
    private let transport: any NativeHTTPTransport
    private let authorize: @Sendable () throws -> Void
    private let now: @Sendable () -> Date
    private let sessionRejected: @Sendable () async -> Void

    init(grant: NativeSessionGrant, installationID: UUID, advertised: Bool,
         pauseAdvertised: Bool = false,
         transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(),
         authorize: @escaping @Sendable () throws -> Void,
         now: @escaping @Sendable () -> Date = { Date() },
         sessionRejected: @escaping @Sendable () async -> Void = {}) {
        self.grant = grant
        self.installationID = installationID
        self.advertised = advertised
        supportsPause = advertised && pauseAdvertised
        self.transport = transport
        self.authorize = authorize
        self.now = now
        self.sessionRejected = sessionRejected
        binding = NativeDeviceLinkBinding(issuer: grant.session.issuer, sessionID: grant.session.sessionId,
                                          accountBinding: NativeDeviceLinkRelay.accountBinding(for: grant.session))
    }

    func prepare(linkID: String, role: NativeMacPeerWebFallbackRole, ticket: String) async throws
        -> NativeMacPeerWebFallbackState {
        guard Self.validTicket(ticket) else { throw NativeDeviceLinkRelayError.invalidResponse }
        return try await registration(.prepare, linkID: linkID, fields: ["role": role.rawValue, "ticket": ticket])
    }

    func approve(linkID: String, hostTicket: String, guestTicket: String) async throws
        -> NativeMacPeerWebFallbackState {
        guard Self.validTicket(hostTicket), Self.validTicket(guestTicket), hostTicket != guestTicket else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        return try await registration(.approve, linkID: linkID,
                                      fields: ["hostTicket": hostTicket, "guestTicket": guestTicket])
    }

    func status(linkID: String) async throws -> NativeMacPeerWebFallbackState {
        try await registration(.status, linkID: linkID)
    }

    func pauseStatus(linkID: String) async throws -> NativeMacPeerWebPauseStatus {
        let reply = try await requestWithStatus(.status, linkID: linkID,
            fields: ["includePause": true], expectedStatuses: [200, 503], pauseOperation: true)
        if reply.status == 503 {
            guard Self.errorCode(reply.object) == "mac_fallback_peer_unavailable" else {
                throw NativeDeviceLinkRelayError.refusal(status: 503, data: reply.data)
            }
            guard let view = Self.pauseSnapshot(reply.object) else { throw NativeDeviceLinkRelayError.invalidResponse }
            return .peerUnavailable(view)
        }
        guard reply.object["linkId"] as? String == linkID else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        if Set(reply.object.keys) == ["linkId", "state", "expiresAt"],
           reply.object["state"] as? String == "pending",
           let expiry = Self.expiry(reply.object["expiresAt"]) {
            return .pending(expiresAt: expiry)
        }
        guard let view = Self.activePause(reply.object, linkID: linkID) else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        return .active(view)
    }

    func setPause(linkID: String, paused: Bool, expectedRevision: UInt64) async throws
        -> NativeMacPeerWebPauseWriteResult {
        guard expectedRevision < Self.maximumRevision else { throw NativeDeviceLinkRelayError.invalidResponse }
        let reply = try await requestWithStatus(.setPause, linkID: linkID,
            fields: ["paused": paused, "expectedRevision": expectedRevision],
            expectedStatuses: [200, 409, 503], pauseOperation: true)
        switch reply.status {
        case 200:
            guard let view = Self.activePause(reply.object, linkID: linkID),
                  view.local.paused == paused, view.local.revision == expectedRevision + 1 else {
                throw NativeDeviceLinkRelayError.invalidResponse
            }
            return .applied(view)
        case 409:
            guard Self.errorCode(reply.object) == "mac_fallback_pause_conflict" else {
                throw NativeDeviceLinkRelayError.refusal(status: 409, data: reply.data)
            }
            guard let view = Self.pauseSnapshot(reply.object) else { throw NativeDeviceLinkRelayError.invalidResponse }
            return .conflict(view)
        case 503:
            guard Self.errorCode(reply.object) == "mac_fallback_peer_unavailable" else {
                throw NativeDeviceLinkRelayError.refusal(status: 503, data: reply.data)
            }
            guard let view = Self.pauseSnapshot(reply.object) else { throw NativeDeviceLinkRelayError.invalidResponse }
            return .peerUnavailable(view)
        default: throw NativeDeviceLinkRelayError.invalidResponse
        }
    }

    func send(linkID: String, frame: String) async throws -> String {
        guard Self.validFrame(frame) else { throw NativeDeviceLinkRelayError.invalidResponse }
        let reply = try await request(.send, linkID: linkID, fields: ["frame": frame], expectedStatus: 202)
        guard Set(reply.keys) == ["id"], let id = Self.deliveryID(reply["id"]) else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        return id
    }

    func receive(linkID: String, waitMilliseconds: Int) async throws -> [NativeMacPeerWebFallbackEvent] {
        guard (0...Self.maximumWaitMilliseconds).contains(waitMilliseconds) else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        let reply = try await request(.receive, linkID: linkID, fields: ["waitMs": waitMilliseconds])
        guard Set(reply.keys) == ["events"], let rows = reply["events"] as? [[String: Any]], rows.count <= 16 else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        var ids = Set<String>()
        return try rows.map { row in
            guard Set(row.keys) == ["id", "linkId", "frame"], row["linkId"] as? String == linkID,
                  let id = Self.deliveryID(row["id"]), ids.insert(id).inserted,
                  let frame = row["frame"] as? String, Self.validFrame(frame) else {
                throw NativeDeviceLinkRelayError.invalidResponse
            }
            return NativeMacPeerWebFallbackEvent(id: id, linkID: linkID, frame: frame)
        }
    }

    func acknowledge(linkID: String, id: String) async throws {
        guard Self.deliveryID(id) != nil else { throw NativeDeviceLinkRelayError.invalidResponse }
        let reply = try await request(.ack, linkID: linkID, fields: ["id": id])
        guard Set(reply.keys) == ["acked"], let ack = reply["acked"] as? NSNumber,
              CFGetTypeID(ack) == CFBooleanGetTypeID(), ack.boolValue else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
    }

    func revoke(linkID: String) async throws {
        let reply = try await request(.revoke, linkID: linkID)
        guard Set(reply.keys) == ["linkId", "state"], reply["linkId"] as? String == linkID,
              reply["state"] as? String == "revoked" else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
    }

    private func registration(_ action: Action, linkID: String, fields: [String: Any] = [:]) async throws
        -> NativeMacPeerWebFallbackState {
        let reply = try await request(action, linkID: linkID, fields: fields)
        guard reply["linkId"] as? String == linkID else { throw NativeDeviceLinkRelayError.invalidResponse }
        switch reply["state"] as? String {
        case "active" where Set(reply.keys) == ["linkId", "state"]:
            return .active
        case "pending" where Set(reply.keys) == ["linkId", "state", "expiresAt"]:
            guard let date = Self.expiry(reply["expiresAt"]) else { throw NativeDeviceLinkRelayError.invalidResponse }
            return .pending(expiresAt: date)
        default:
            throw NativeDeviceLinkRelayError.invalidResponse
        }
    }

    private func request(_ action: Action, linkID: String, fields: [String: Any] = [:],
                         expectedStatus: Int = 200) async throws -> [String: Any] {
        try await requestWithStatus(action, linkID: linkID, fields: fields,
                                    expectedStatuses: [expectedStatus]).object
    }

    private struct Reply {
        let status: Int
        let object: [String: Any]
        let data: Data
    }

    private func requestWithStatus(_ action: Action, linkID: String, fields: [String: Any] = [:],
                                   expectedStatuses: Set<Int>, pauseOperation: Bool = false) async throws -> Reply {
        try checkAuthorization(action, pauseOperation: pauseOperation)
        guard NativeAuthValidation.isBase64URL(linkID, count: 32) else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        let endpoint = binding.issuer.endpoint(Self.route)
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: 25)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Native-Protocol")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.setValue("Bearer " + grant.accessToken.rawValue, forHTTPHeaderField: "Authorization")
        var payload = fields
        payload["action"] = action.rawValue
        payload["linkId"] = linkID
        request.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let maximumBytes = action == .receive ? Self.maximumReplyBytes : 16_384
        let response: NativeHTTPResult
        do { response = try await transport.send(request, maximumResponseBytes: maximumBytes) }
        catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw NativeDeviceLinkRelayError.transportUnavailable
        }
        try checkAuthorization(action, pauseOperation: pauseOperation)
        guard response.url == endpoint, response.data.count <= maximumBytes else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        if response.statusCode == 401 { await sessionRejected() }
        if supportsPause, (action == .send || action == .receive), response.statusCode == 409,
           response.mimeType?.lowercased() == "application/json",
           Self.isPausedRefusal(response.data) { throw NativeMacPeerWebPauseError.paused }
        guard expectedStatuses.contains(response.statusCode) else {
            throw NativeDeviceLinkRelayError.refusal(status: response.statusCode, data: response.data)
        }
        guard response.mimeType?.lowercased() == "application/json" else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        do {
            try StrictLocalJSONDocument.validate(response.data)
            guard let object = try JSONSerialization.jsonObject(with: response.data) as? [String: Any] else {
                throw NativeDeviceLinkRelayError.invalidResponse
            }
            return Reply(status: response.statusCode, object: object, data: response.data)
        } catch { throw NativeDeviceLinkRelayError.invalidResponse }
    }

    private func checkAuthorization(_ action: Action, pauseOperation: Bool = false) throws {
        try Task.checkCancellation()
        guard grant.session.hasDeviceLinkConsent, grant.session.expiresAt > now(),
              Self.acceptsWebIssuer(binding.issuer) else {
            throw NativeDeviceLinkRelayError.sessionUnavailable
        }
        guard advertised || action == .revoke else {
            throw NativeDeviceLinkRelayError.transportUnavailable
        }
        guard !pauseOperation || supportsPause else { throw NativeDeviceLinkRelayError.transportUnavailable }
        try authorize()
    }

    private static func acceptsWebIssuer(_ issuer: NativeIssuer) -> Bool {
#if DEBUG && !FUSION_RELEASE_BUILD
        !NativeMacPeerLocalBootstrap.isFixtureOrigin(issuer) &&
            issuer.rawValue != "https://fusion-device-link-fixture.example.test"
#else
        !NativeMacPeerLocalBootstrap.isFixtureOrigin(issuer)
#endif
    }

    private static func isPausedRefusal(_ data: Data) -> Bool {
        guard (try? StrictLocalJSONDocument.validate(data)) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return Set(object.keys) == ["error"] && errorCode(object) == "mac_fallback_paused"
    }

    private static func errorCode(_ object: [String: Any]) -> String? {
        guard let error = object["error"] as? [String: Any], Set(error.keys) == ["code"] else { return nil }
        return error["code"] as? String
    }

    private static func activePause(_ object: [String: Any], linkID: String) -> NativeMacPeerWebPauseView? {
        guard Set(object.keys) == ["linkId", "state", "pause"],
              object["linkId"] as? String == linkID, object["state"] as? String == "active" else { return nil }
        return pauseView(object["pause"])
    }

    private static func pauseSnapshot(_ object: [String: Any]) -> NativeMacPeerWebPauseView? {
        guard Set(object.keys) == ["error", "pause"] else { return nil }
        return pauseView(object["pause"])
    }

    private static func pauseView(_ value: Any?) -> NativeMacPeerWebPauseView? {
        guard let object = value as? [String: Any], Set(object.keys) == ["local", "peer"],
              let local = pauseSide(object["local"]), let peer = pauseSide(object["peer"]) else { return nil }
        return .init(local: local, peer: peer)
    }

    private static func pauseSide(_ value: Any?) -> NativeMacPeerWebPauseView.Side? {
        guard let object = value as? [String: Any], Set(object.keys) == ["paused", "revision"],
              let flag = object["paused"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
              let revision = revision(object["revision"]) else { return nil }
        return .init(paused: flag.boolValue, revision: revision)
    }

    private static func revision(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let type = String(validatingUTF8: number.objCType),
              ["c", "C", "s", "S", "i", "I", "l", "L", "q", "Q"].contains(type),
              let revision = UInt64(number.stringValue), revision <= maximumRevision else { return nil }
        return revision
    }

    private static func validTicket(_ value: String) -> Bool {
        (try? NativeDeviceLinkCrypto.decodeBase64url(value, expectedLength: 32)) != nil
    }

    private static func validFrame(_ value: String) -> Bool {
        (try? NativeDeviceLinkCrypto.decodeBase64url(value)) != nil
    }

    private static func deliveryID(_ value: Any?) -> String? {
        guard let value = value as? String, let id = UUID(uuidString: value),
              id.uuidString.lowercased() == value else { return nil }
        return value
    }

    private static func expiry(_ value: Any?) -> Date? {
        guard let value = value as? String, value.utf8.count == 24, value.hasSuffix("Z") else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = format.date(from: value), format.string(from: date) == value else { return nil }
        return date
    }
}
#endif
