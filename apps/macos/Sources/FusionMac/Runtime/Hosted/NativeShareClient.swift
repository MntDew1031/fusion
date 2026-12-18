import Foundation
import FusionCore

enum NativeShareError: Error, LocalizedError, Equatable, Sendable {
    case consentRequired, serviceDisabled, unauthorized, forbidden, updateRequired
    case invalidRequest, invalidResponse, unavailable, conflict, tooLarge, shareMissing

    var errorDescription: String? {
        switch self {
        case .consentRequired: "Allow sharing for this account to continue."
        case .serviceDisabled: "Sharing is off on this Cloud server"
        case .unauthorized, .forbidden: "This sharing permission has expired or no longer allows this action."
        case .updateRequired: "Update Fusion Mac or the server to use hosted sharing."
        case .invalidRequest: "The selected messages or settings cannot be shared."
        case .invalidResponse, .unavailable: "Fusion could not confirm the request. Check your links or citation storage before trying again."
        case .conflict: "This chat already has a link or your account has reached its active link limit."
        case .tooLarge: "The selected messages exceed the 512 KB share limit."
        case .shareMissing: "This share link is unavailable."
        }
    }
}

enum NativeShareExpiration: String, CaseIterable, Encodable, Sendable { case hour, day, week, month }

struct NativeShareReview: Sendable {
    struct Message: Encodable, Equatable, Sendable {
        enum Role: String, Encodable, Sendable { case user, assistant }
        let role: Role
        let text: String
    }

    let threadID: UUID
    let title: String
    let messages: [Message]

    init(archive: NativeChatPortableConversation) throws {
        guard let threadID = UUID(uuidString: archive.threadId) else { throw NativeShareError.invalidRequest }
        let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))
        let title = NativeChatPortableConversation.sanitize(archive.title.trimmingCharacters(in: whitespace))
        guard (1...160).contains(title.utf16.count) else { throw NativeShareError.invalidRequest }
        let messages: [Message] = archive.messages.compactMap { message in
            guard !message.text.isEmpty, message.role != .system else { return nil }
            return Message(role: message.role == .user ? .user : .assistant, text: NativeChatPortableConversation.sanitize(message.text))
        }
        guard !messages.isEmpty else { throw NativeShareError.invalidRequest }
        self.threadID = threadID
        self.title = title
        self.messages = messages
    }
}

struct NativeShareLink: Identifiable, Equatable, Sendable {
    let id: UUID
    let threadID: UUID
    let title: String
    let createdAt: Date
    let updatedAt: Date
    let expiresAt: Date
    let viewerURL: URL
}

/// Bound to the account that listed it; the source preserves the viewer's access policy.
struct NativeAccountShareLink: Identifiable, Equatable, Sendable {
    enum Source: String, Codable, Sendable { case native, web }
    let id: UUID
    let threadID: String
    let title: String
    let createdAt: Date
    let updatedAt: Date
    let expiresAt: Date
    let viewerURL: URL
    let source: Source
    fileprivate let account: NativeAccountKey
}

struct NativeCitationStorage: Decodable, Equatable, Sendable {
    static let retentionChoices = [7, 30, 90]
    let retentionDays: Int
    let allowedRetentionDays: [Int]
    let recordCount: Int
    let sourceCount: Int
    let usedBytes: Int
    let maxRecords: Int
    let maxBytes: Int
    let oldestAt: Date?
    let newestAt: Date?

    fileprivate func validate() throws {
        guard Self.retentionChoices.contains(retentionDays),
              allowedRetentionDays.sorted() == Self.retentionChoices,
              [recordCount, sourceCount, usedBytes, maxRecords, maxBytes].allSatisfy({ $0 >= 0 })
        else { throw NativeShareError.invalidResponse }
        if recordCount == 0 {
            guard oldestAt == nil, newestAt == nil, sourceCount == 0, usedBytes == 0
            else { throw NativeShareError.invalidResponse }
        } else {
            guard let oldestAt, let newestAt, oldestAt <= newestAt else { throw NativeShareError.invalidResponse }
        }
    }
}

struct NativeCitationStorageChange: Decodable, Equatable, Sendable {
    let storage: NativeCitationStorage
    let removedRecords: Int
    let removedBytes: Int
}

struct NativeShareClient: Sendable {
    static let createConfirmation = "CREATE SHARE LINK"
    static let updateConfirmation = "UPDATE SHARE LINK"
    static let managementCapability = "share-management-v1"
    static let deleteCitationConfirmation = "DELETE CITATION EVIDENCE"
    private static let sharesPath = "/api/native/v1/shares"
    private static let accountSharesPath = "/api/native/v1/shares/account"
    private static let citationsPath = "/api/native/v1/citations/storage"
    private static let responseLimit = 65_536

    private let grant: NativeSessionGrant
    private let handshake: NativeHostedHandshake
    private let handshakeIssuer: NativeIssuer
    private let transport: any NativeHTTPTransport
    private let now: @Sendable () -> Date
    private let authorize: @Sendable () throws -> Void

    init(grant: NativeSessionGrant, handshake: NativeHostedHandshake, handshakeIssuer: NativeIssuer,
         transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(),
         now: @escaping @Sendable () -> Date = { Date() },
         authorize: @escaping @Sendable () throws -> Void) {
        self.grant = grant
        self.handshake = handshake
        self.handshakeIssuer = handshakeIssuer
        self.transport = transport
        self.now = now
        self.authorize = authorize
    }

    func list() async throws -> [NativeShareLink] {
        let response: SharesEnvelope = try await requestResult("GET", path: Self.sharesPath)
        guard response.shares.count <= 24, Set(response.shares.map(\.id)).count == response.shares.count
        else { throw NativeShareError.invalidResponse }
        let links = try response.shares.map { try $0.link(issuer: grant.session.issuer) }
        try validateAccess()
        return links
    }

    var supportsManagement: Bool {
        handshake.isCompatible && handshakeIssuer == grant.session.issuer &&
            handshake.capabilities.contains(NativeSession.shareCapability) &&
            handshake.capabilities.contains(Self.managementCapability)
    }

    private var account: NativeAccountKey {
        NativeAccountKey(issuer: grant.session.issuer, ownerId: grant.session.account.ownerId)
    }

    private func owns(_ link: NativeAccountShareLink) -> Bool {
        link.account.issuer == grant.session.issuer &&
            link.account.ownerId.utf8.elementsEqual(grant.session.account.ownerId.utf8)
    }

    /// Older servers keep their existing native-only catalog and wire contract.
    func listAccount() async throws -> [NativeAccountShareLink] {
        let path = supportsManagement ? Self.accountSharesPath : Self.sharesPath
        let response: SharesEnvelope = try await requestResult("GET", path: path)
        guard response.shares.count <= 24, Set(response.shares.map(\.id)).count == response.shares.count
        else { throw NativeShareError.invalidResponse }
        let links = try response.shares.map { try $0.accountLink(account: account, managed: supportsManagement) }
        try validateAccess()
        return links
    }

    func update(_ existing: NativeAccountShareLink, review: NativeShareReview,
                expiration: NativeShareExpiration, confirmation: String) async throws -> NativeShareLink {
        try validateAccess()
        guard supportsManagement else { throw NativeShareError.updateRequired }
        guard owns(existing), existing.source == .native,
              UUID(uuidString: existing.threadID) == review.threadID, confirmation == Self.updateConfirmation
        else { throw NativeShareError.invalidRequest }
        let body = try encoded(UpdateShare(id: existing.id.uuidString.lowercased(), confirmation: confirmation,
            threadId: review.threadID.uuidString.lowercased(), title: review.title, messages: review.messages,
            expiration: expiration), limit: NativeChatPortableConversation.maximumBytes)
        let response: ShareEnvelope = try await requestResult("PUT", path: Self.sharesPath, body: body)
        let link = try response.share.link(issuer: grant.session.issuer)
        guard link.id == existing.id, link.threadID == review.threadID, link.viewerURL == existing.viewerURL,
              link.createdAt == existing.createdAt, link.updatedAt >= existing.updatedAt,
              link.title.utf8.elementsEqual(review.title.utf8)
        else { throw NativeShareError.invalidResponse }
        try validateAccess()
        return link
    }

    func revoke(_ link: NativeAccountShareLink) async throws {
        try validateAccess()
        guard owns(link) else { throw NativeShareError.invalidRequest }
        guard supportsManagement else {
            guard link.source == .native else { throw NativeShareError.updateRequired }
            return try await revoke(id: link.id)
        }
        let body = try encoded(RevokeAccountShare(id: link.id.uuidString.lowercased(), source: link.source), limit: 2_000)
        let result = try await send("DELETE", path: Self.accountSharesPath, body: body)
        guard result.statusCode == 204, result.data.isEmpty else { throw NativeShareError.invalidResponse }
        try validateAccess()
    }

    func create(_ review: NativeShareReview, expiration: NativeShareExpiration, confirmation: String) async throws -> NativeShareLink {
        guard confirmation == Self.createConfirmation else { throw NativeShareError.invalidRequest }
        let body = try encoded(CreateShare(confirmation: confirmation, threadId: review.threadID.uuidString.lowercased(),
            title: review.title, messages: review.messages, expiration: expiration), limit: NativeChatPortableConversation.maximumBytes)
        let response: ShareEnvelope = try await requestResult("POST", path: Self.sharesPath, body: body, status: 201)
        let link = try response.share.link(issuer: grant.session.issuer)
        guard link.threadID == review.threadID, link.title.utf8.elementsEqual(review.title.utf8)
        else { throw NativeShareError.invalidResponse }
        try validateAccess()
        return link
    }

    func revoke(id: UUID) async throws {
        let result = try await send("DELETE", path: Self.sharesPath, body: encoded(RevokeShare(id: id.uuidString.lowercased()), limit: 2_000))
        guard result.statusCode == 204, result.data.isEmpty else { throw NativeShareError.invalidResponse }
        try validateAccess()
    }

    func citationStorage() async throws -> NativeCitationStorage {
        let response: StorageEnvelope = try await requestResult("GET", path: Self.citationsPath)
        try response.storage.validate()
        try validateAccess()
        return response.storage
    }

    func setCitationRetention(_ days: Int) async throws -> NativeCitationStorageChange {
        guard NativeCitationStorage.retentionChoices.contains(days) else { throw NativeShareError.invalidRequest }
        let result = try await citationChange("PATCH", payload: Retention(retentionDays: days))
        guard result.storage.retentionDays == days else { throw NativeShareError.invalidResponse }
        return result
    }

    func deleteExpiredCitations() async throws -> NativeCitationStorageChange {
        try await citationChange("DELETE", payload: Cleanup(scope: "expired", confirmation: nil))
    }

    func deleteAllCitations(confirmation: String) async throws -> NativeCitationStorageChange {
        guard confirmation == Self.deleteCitationConfirmation else { throw NativeShareError.invalidRequest }
        let result = try await citationChange("DELETE", payload: Cleanup(scope: "all", confirmation: confirmation))
        guard result.storage.recordCount == 0 else { throw NativeShareError.invalidResponse }
        return result
    }

    private func citationChange(_ method: String, payload: some Encodable) async throws -> NativeCitationStorageChange {
        let result: NativeCitationStorageChange = try await requestResult(method, path: Self.citationsPath,
            body: encoded(payload, limit: 2_000))
        try result.storage.validate()
        guard result.removedRecords >= 0, result.removedBytes >= 0 else { throw NativeShareError.invalidResponse }
        try validateAccess()
        return result
    }

    private func encoded(_ value: some Encodable, limit: Int) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= limit else { throw NativeShareError.tooLarge }
        return bytes
    }

    private func requestResult<T: Decodable>(_ method: String, path: String, body: Data? = nil, status: Int = 200) async throws -> T {
        let response = try await send(method, path: path, body: body)
        guard response.statusCode == status, response.mimeType?.lowercased() == "application/json",
              let decoded = try? Self.decoder().decode(T.self, from: response.data)
        else { throw NativeShareError.invalidResponse }
        return decoded
    }

    private func validateAccess() throws {
        try Task.checkCancellation()
        guard handshakeIssuer == grant.session.issuer, handshake.isCompatible else { throw NativeShareError.updateRequired }
        guard handshake.capabilities.contains(NativeSession.shareCapability) else { throw NativeShareError.serviceDisabled }
        guard grant.session.hasShareConsent, grant.session.expiresAt > now() else { throw NativeShareError.consentRequired }
        try authorize()
    }

    private func send(_ method: String, path: String, body: Data?) async throws -> NativeHTTPResult {
        let url = grant.session.issuer.endpoint(path)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: CookieFreeNativeHTTPTransport.requestTimeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Hosted-Protocol")
        request.setValue("Bearer " + grant.accessToken.rawValue, forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        try validateAccess()
        let result: NativeHTTPResult
        do {
            result = try await transport.send(request, maximumResponseBytes: Self.responseLimit)
        } catch is CancellationError {
            throw CancellationError()
        } catch NativeIdentityError.redirectRejected, NativeIdentityError.responseTooLarge {
            throw NativeShareError.invalidResponse
        } catch {
            try validateAccess()
            throw NativeShareError.unavailable
        }
        try validateAccess()
        guard result.url.absoluteString == url.absoluteString, result.data.count <= Self.responseLimit
        else { throw NativeShareError.invalidResponse }
        func errorCode() -> String? {
            (try? JSONDecoder().decode(Failure.self, from: result.data))?.error.code
        }
        switch result.statusCode {
        case 200, 201, 204: return result
        case 400: throw NativeShareError.invalidRequest
        case 401: throw NativeShareError.unauthorized
        case 403: throw NativeShareError.forbidden
        case 404:
            if ["DELETE", "PUT"].contains(method), [Self.sharesPath, Self.accountSharesPath].contains(path),
               errorCode() == "share_not_found" { throw NativeShareError.shareMissing }
            if path == Self.accountSharesPath || method == "PUT" { throw NativeShareError.updateRequired }
            throw NativeShareError.serviceDisabled
        case 405 where path == Self.accountSharesPath || method == "PUT": throw NativeShareError.updateRequired
        case 409 where errorCode() == "share_conflict": throw NativeShareError.conflict
        case 413: throw NativeShareError.tooLarge
        case 426: throw NativeShareError.updateRequired
        case 500...599: throw NativeShareError.unavailable
        default: throw NativeShareError.invalidResponse
        }
    }

    private static func decoder() -> JSONDecoder {
        let value = JSONDecoder()
        value.dateDecodingStrategy = .custom { decoder in
            let data = try decoder.singleValueContainer()
            let string = try data.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: string) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: string) else { throw NativeShareError.invalidResponse }
            return date
        }
        return value
    }

    private struct WireLink: Decodable {
        let id: UUID
        let threadId: String
        let title: String
        let createdAt: Date
        let updatedAt: Date
        let expiresAt: Date
        let viewerPath: String
        let source: NativeAccountShareLink.Source?

        func accountLink(account: NativeAccountKey, managed: Bool) throws -> NativeAccountShareLink {
            let kind: NativeAccountShareLink.Source
            if managed {
                guard let source else { throw NativeShareError.invalidResponse }
                kind = source
            } else {
                guard source == nil || source == .native else { throw NativeShareError.invalidResponse }
                kind = .native
            }
            guard (1...160).contains(threadId.utf16.count),
                  !threadId.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  kind != .native || UUID(uuidString: threadId) != nil
            else { throw NativeShareError.invalidResponse }
            let url = try viewerURL(issuer: account.issuer)
            return NativeAccountShareLink(id: id, threadID: threadId, title: title, createdAt: createdAt,
                updatedAt: updatedAt, expiresAt: expiresAt, viewerURL: url, source: kind, account: account)
        }

        func link(issuer: NativeIssuer) throws -> NativeShareLink {
            guard let thread = UUID(uuidString: threadId), source == nil || source == .native
            else { throw NativeShareError.invalidResponse }
            let url = try viewerURL(issuer: issuer)
            return NativeShareLink(id: id, threadID: thread, title: title, createdAt: createdAt, updatedAt: updatedAt,
                                   expiresAt: expiresAt, viewerURL: url)
        }

        private func viewerURL(issuer: NativeIssuer) throws -> URL {
            guard viewerPath.hasPrefix("/share/"),
                  NativeAuthValidation.isBase64URL(String(viewerPath.dropFirst("/share/".count)), count: 43),
                  (1...160).contains(title.utf16.count), createdAt <= updatedAt, updatedAt < expiresAt
            else { throw NativeShareError.invalidResponse }
            return issuer.endpoint(viewerPath)
        }
    }

    private struct CreateShare: Encodable {
        let confirmation: String
        let threadId: String
        let title: String
        let messages: [NativeShareReview.Message]
        let expiration: NativeShareExpiration
    }
    private struct UpdateShare: Encodable {
        let id: String
        let confirmation: String
        let threadId: String
        let title: String
        let messages: [NativeShareReview.Message]
        let expiration: NativeShareExpiration
    }
    private struct RevokeAccountShare: Encodable { let id: String; let source: NativeAccountShareLink.Source }
    private struct RevokeShare: Encodable { let id: String }
    private struct Retention: Encodable { let retentionDays: Int }
    private struct Cleanup: Encodable { let scope: String; let confirmation: String? }
    private struct ShareEnvelope: Decodable { let share: WireLink }
    private struct SharesEnvelope: Decodable { let shares: [WireLink] }
    private struct StorageEnvelope: Decodable { let storage: NativeCitationStorage }
    private struct Failure: Decodable {
        struct Detail: Decodable { let code: String }
        let error: Detail
    }
}
