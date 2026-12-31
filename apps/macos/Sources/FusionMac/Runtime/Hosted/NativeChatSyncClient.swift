import Foundation
import FusionCore

enum NativeChatSyncError: Error, Equatable {
    case unauthorized, forbidden, disabled, incompatible, unavailable, invalidResponse, limit
    case fullResync, snapshotInvalid, operationExpired, operationConflict, wrongAccount
    case snapshotPreparing(retryAfter: TimeInterval)
    case ownerLimit(NativeChatSyncOwnerLimit)
}

struct NativeChatSyncOwnerLimit: Decodable, Equatable, Sendable {
    struct Counts: Decodable, Equatable, Sendable {
        let chats: Int
        let messages: Int
        let bytes: Int?
    }

    let actual: Counts
    let limits: Counts

    var notice: String? {
        guard actual.chats >= 0, actual.messages >= 0, (actual.bytes ?? 0) >= 0,
              limits.chats > 0, limits.messages > 0, let byteLimit = limits.bytes, byteLimit > 0 else { return nil }
        if actual.chats > limits.chats {
            return "Your account has \(actual.chats.formatted()) chats; sync supports up to \(limits.chats.formatted())."
        }
        if actual.messages > limits.messages {
            return "Your account has \(actual.messages.formatted()) messages; sync supports up to \(limits.messages.formatted())."
        }
        if let used = actual.bytes, used > byteLimit {
            return "Your account has \(used.formatted()) bytes of chat data; sync supports up to \(byteLimit.formatted()) bytes."
        }
        return nil
    }
}

struct NativeChatSyncFeed: Decodable, Sendable {
    struct Change: Decodable, Sendable { let sequence: Int; let entry: NativeChatSyncEntry }
    let changes: [Change]
    let cursor: String
    let hasMore: Bool
}

struct NativeChatSyncSnapshotPage: Decodable, Sendable {
    let snapshotId: UUID
    let capturedAt: Int64
    let expiresAt: Int64
    let entries: [NativeChatSyncEntry]
    let hasMore: Bool
    let nextPageToken: String?
    let cursor: String?
}

struct NativeChatSyncWrite: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case write, delete, undo }
    let kind: Kind
    let expectedRevision: String?
    let entry: NativeChatSyncEntry?
    let chatId: String?

    init(entry: NativeChatSyncEntry, expectedRevision: String?) {
        kind = .write; self.entry = entry; self.expectedRevision = expectedRevision; chatId = nil
    }

    init(kind: Kind, chatId: String, expectedRevision: String) {
        self.kind = kind; self.chatId = chatId; self.expectedRevision = expectedRevision; entry = nil
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(kind, forKey: .kind)
        try fields.encode(expectedRevision, forKey: .expectedRevision)
        try fields.encodeIfPresent(entry, forKey: .entry)
        try fields.encodeIfPresent(chatId, forKey: .chatId)
    }
}

struct NativeChatSyncOutcome: Codable, Equatable, Sendable {
    struct Result: Codable, Equatable, Sendable {
        enum Status: String, Codable, Sendable { case applied, unchanged, conflict }
        let status: Status
        let chatId: String
        let messageId: String?
        let revision: String?
        let currentRevision: String?
        let code: String?
    }
    let results: [Result]
}

struct NativeChatSyncPrepared: Codable, Sendable {
    private struct Body: Encodable { let action = "batch"; let operationId: String; let changes: [NativeChatSyncWrite] }
    let operationId: String
    let bytes: Data

    static let maximumChanges = 100

    init(_ changes: [NativeChatSyncWrite], now: Date = .now) throws {
        guard (1...Self.maximumChanges).contains(changes.count) else { throw NativeChatSyncError.limit }
        let millis = Int64(now.timeIntervalSince1970 * 1_000)
        operationId = "\(millis):\(UUID().uuidString.lowercased())"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        bytes = try encoder.encode(Body(operationId: operationId, changes: changes))
        guard bytes.count <= NativeChatSyncClient.maximumBytes else { throw NativeChatSyncError.limit }
    }
}

struct NativeChatSyncClient: Sendable {
    private struct Rejection: Decodable {
        struct Detail: Decodable {
            let code: String
            let ownerLimit: NativeChatSyncOwnerLimit?
            let retryAfter: Int?

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                code = try values.decode(String.self, forKey: .code)
                ownerLimit = code == "owner_limit" ? try? NativeChatSyncOwnerLimit(from: decoder) : nil
                retryAfter = try? values.decode(Int.self, forKey: .retryAfter)
            }

            private enum CodingKeys: String, CodingKey { case code, retryAfter }
        }
        let error: Detail
    }
    private struct Receipt: Decodable {
        let operationId: String
        let status: String
        let httpStatus: Int
        let result: NativeChatSyncOutcome
    }

    static let maximumBytes = 1_000_000
    let grant: NativeSessionGrant
    let transport: any NativeHTTPTransport
    let authorize: @Sendable () throws -> Void
    let now: @Sendable () -> Date
    var publication: NativeMemoryVault.ImportPublication? = nil

    func feed(cursor: String) async throws -> NativeChatSyncFeed {
        let response = try await send(query: [URLQueryItem(name: "cursor", value: cursor),
                                              URLQueryItem(name: "recovery", value: "snapshot")])
        return try decode(response)
    }

    func snapshot(pageToken: String?) async throws -> NativeChatSyncSnapshotPage {
        var query = [URLQueryItem(name: "snapshot", value: "1")]
        if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(240)
        while true {
            do {
                return try decode(await send(query: query))
            } catch NativeChatSyncError.snapshotPreparing(let retryAfter) {
                let delay = Duration.seconds(retryAfter)
                guard clock.now + delay <= deadline else {
                    throw NativeChatSyncError.snapshotPreparing(retryAfter: retryAfter)
                }
                try await clock.sleep(for: delay)
            }
        }
    }

    private func retryDelay(_ header: String?, fallback: Int?) -> TimeInterval {
        var advertised = fallback.map(TimeInterval.init) ?? 5
        if let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty, value.utf8.count <= 64 {
            if value.utf8.allSatisfy({ (48...57).contains($0) }), let seconds = TimeInterval(value) {
                advertised = seconds
            } else {
                let date = DateFormatter()
                date.locale = Locale(identifier: "en_US_POSIX")
                date.timeZone = TimeZone(secondsFromGMT: 0)
                date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let retryAt = date.date(from: value) { advertised = retryAt.timeIntervalSince(now()) }
            }
        }
        let bounded = min(60, max(2, advertised))
        return bounded + .random(in: 0...min(1, 60 - bounded))
    }

    func dispatch(_ prepared: NativeChatSyncPrepared) async throws -> NativeChatSyncOutcome {
        try decode(await send(body: prepared.bytes), accepting: [200, 409])
    }

    func receipt(_ prepared: NativeChatSyncPrepared) async throws -> NativeChatSyncOutcome? {
        let response = try await send(query: [URLQueryItem(name: "operationId", value: prepared.operationId)])
        if response.statusCode == 404,
           (try? JSONDecoder().decode(Rejection.self, from: response.data).error.code) == "operation_not_found" { return nil }
        let receipt: Receipt = try decode(response)
        guard receipt.operationId == prepared.operationId, receipt.status == "completed",
              [200, 409].contains(receipt.httpStatus) else { throw NativeChatSyncError.invalidResponse }
        return receipt.result
    }

    private func send(query: [URLQueryItem] = [], body: Data? = nil) async throws -> NativeHTTPResult {
        try authorize()
        guard grant.session.hasChatSyncConsent, grant.session.expiresAt > now() else { throw NativeChatSyncError.unauthorized }
        var components = URLComponents(url: grant.session.issuer.endpoint("/api/native/v1/chat-sync"), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw NativeChatSyncError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: CookieFreeNativeHTTPTransport.requestTimeout)
        request.httpShouldHandleCookies = false
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.setValue("Bearer " + grant.accessToken.rawValue, forHTTPHeaderField: "Authorization")
        if let body {
            guard body.count <= Self.maximumBytes else { throw NativeChatSyncError.limit }
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let response = try await transport.send(request, maximumResponseBytes: Self.maximumBytes)
        try Task.checkCancellation()
        try authorize()
        guard response.url == url, response.data.count <= Self.maximumBytes else { throw NativeChatSyncError.invalidResponse }
        let rejection = (try? JSONDecoder().decode(Rejection.self, from: response.data))?.error
        switch (response.statusCode, rejection?.code) {
        case (401, _): throw NativeChatSyncError.unauthorized
        case (403, _): throw NativeChatSyncError.forbidden
        case (404, "chat_sync_disabled"), (404, nil): throw NativeChatSyncError.disabled
        case (409, "cursor_invalid"), (409, "feed_gap"): throw NativeChatSyncError.fullResync
        case (409, "snapshot_invalid"): throw NativeChatSyncError.snapshotInvalid
        case (409, "operation_id_conflict"): throw NativeChatSyncError.operationConflict
        case (410, _): throw NativeChatSyncError.operationExpired
        case (413, "owner_limit"):
            if let details = rejection?.ownerLimit, details.notice != nil {
                throw NativeChatSyncError.ownerLimit(details)
            }
            throw NativeChatSyncError.limit
        case (413, _): throw NativeChatSyncError.limit
        case (426, _): throw NativeChatSyncError.incompatible
        case (503, "snapshot_busy"), (503, "snapshot_preparing"):
            throw NativeChatSyncError.snapshotPreparing(retryAfter: retryDelay(response.retryAfter, fallback: rejection?.retryAfter))
        case (429, _), (500...599, _): throw NativeChatSyncError.unavailable
        default: return response
        }
    }

    private func decode<T: Decodable>(_ response: NativeHTTPResult, accepting: Set<Int> = [200]) throws -> T {
        guard accepting.contains(response.statusCode), response.mimeType?.lowercased() == "application/json",
              let value = try? JSONDecoder().decode(T.self, from: response.data) else { throw NativeChatSyncError.invalidResponse }
        return value
    }
}
