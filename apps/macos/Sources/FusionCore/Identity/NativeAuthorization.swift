import Foundation

/// Transient PKCE material: intentionally not Codable and redacted in diagnostics.
public struct NativeAuthAttempt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let issuer: NativeIssuer
    public let state: String
    public let codeVerifier: String
    public let consentScopes: Set<NativeHostedConsentScope>
    public var consentScope: NativeHostedConsentScope? { consentScopes.count == 1 ? consentScopes.first : nil }
    public let codeChallenge: String
    public let installationID: UUID?
    public init(issuer: NativeIssuer, state: String, codeVerifier: String, codeChallenge: String,
                consentScope: NativeHostedConsentScope? = nil, consentScopes: Set<NativeHostedConsentScope> = [], installationID: UUID? = nil) throws {
        guard NativeAuthValidation.isBase64URL(state, count: 43), NativeAuthValidation.isVerifier(codeVerifier),
              NativeAuthValidation.isBase64URL(codeChallenge, count: 43) else { throw NativeIdentityError.invalidSecret }
        if let installationID {
            guard installationID.uuid.6 >> 4 == 4, installationID.uuid.8 & 0xc0 == 0x80 else {
                throw NativeIdentityError.invalidSecret
            }
        }
        self.installationID = installationID
        self.issuer = issuer; self.state = state; self.codeVerifier = codeVerifier; self.codeChallenge = codeChallenge
        self.consentScopes = try NativeHostedConsentScope.validated(single: consentScope, multiple: consentScopes)
    }
    public var description: String { "NativeAuthAttempt([redacted])" }
    public var debugDescription: String { description }
}

public struct NativeAuthStart: Equatable, Sendable {
    public let issuer: NativeIssuer
    public let transactionId: UUID
    public let authorizationURL: URL
    public let expiresAt: Date
    public init(issuer: NativeIssuer, transactionId: UUID, authorizationURL: URL, expiresAt: Date) throws {
        guard let parts = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false),
              parts.scheme == issuer.url.scheme, parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/native/auth/authorize",
              parts.queryItems?.count == 1, let item = parts.queryItems?.first,
              item.name == "transactionId", item.value.flatMap(UUID.init(uuidString:)) == transactionId,
              authorizationURL.absoluteString.hasPrefix(issuer.rawValue + "/native/auth/authorize?")
        else { throw NativeIdentityError.invalidResponse }
        self.issuer = issuer; self.transactionId = transactionId; self.authorizationURL = authorizationURL; self.expiresAt = expiresAt
    }
}

public struct NativeAuthCallback: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let redirectURI = "com.obsidian-raven.fusion.mac.dev:/auth/callback"
    public let code: String
    public var description: String { "NativeAuthCallback([redacted])" }
    public var debugDescription: String { description }

    public static func parse(_ url: URL, start: NativeAuthStart, attempt: NativeAuthAttempt, now: Date = Date()) throws -> Self {
        guard start.issuer == attempt.issuer, start.expiresAt > now else { throw NativeIdentityError.expired }
        guard url.absoluteString.utf8.count <= 4096,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "com.obsidian-raven.fusion.mac.dev", parts.host == nil,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/auth/callback", let items = parts.queryItems,
              items.count == 4, Set(items.map(\.name)).count == items.count
        else { throw NativeIdentityError.invalidCallback }
        var fields: [String: String] = [:]
        for item in items { guard let value = item.value, !value.isEmpty else { throw NativeIdentityError.invalidCallback }; fields[item.name] = value }
        let expected: Set<String> = ["transactionId", "state", "issuer", fields["code"] == nil ? "error" : "code"]
        guard Set(fields.keys) == expected, fields["state"] == attempt.state,
              fields["transactionId"].flatMap(UUID.init(uuidString:)) == start.transactionId,
              fields["issuer"] == attempt.issuer.rawValue else { throw NativeIdentityError.invalidCallback }
        if let error = fields["error"] {
            guard error == "access_denied" else { throw NativeIdentityError.invalidCallback }
            throw NativeIdentityError.authorizationDenied
        }
        guard let code = fields["code"], NativeAuthValidation.isBase64URL(code, count: 43) else { throw NativeIdentityError.invalidCallback }
        return Self(code: code)
    }
}
