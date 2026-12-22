import Foundation

public enum NativeIdentityError: Error, LocalizedError, Equatable, Sendable {
    case invalidIssuer, invalidProtocol, invalidResponse, invalidCallback, authorizationDenied
    case expired, signedOut, invalidSecret, transportUnavailable, redirectRejected, responseTooLarge
    case serverRejected, nativeSignInUnsupported, keychainUnavailable, metadataUnavailable, metadataCorrupt, unsupportedMetadataSchema

    public var errorDescription: String? {
        switch self {
        case .invalidIssuer: "Enter a canonical HTTPS server origin without a path, query, or credentials."
        case .invalidProtocol: "This server does not support the required native identity protocol."
        case .invalidResponse: "The server returned an invalid native identity response."
        case .invalidCallback: "The sign-in callback did not match this authorization request."
        case .authorizationDenied: "Sign-in was not approved."
        case .expired: "This authorization or native session has expired."
        case .signedOut: "Signed out, sign in again"
        case .invalidSecret: "The native credential format is invalid."
        case .transportUnavailable: "The identity server could not be reached securely."
        case .redirectRejected: "The identity server attempted an unsupported redirect."
        case .responseTooLarge: "The identity server response exceeded the permitted size."
        case .serverRejected: "The identity server rejected this request."
        case .nativeSignInUnsupported: "This server doesn't support Fusion sign-in yet. Update the server, then try again."
        case .keychainUnavailable: "The native credential could not be accessed securely in Keychain."
        case .metadataUnavailable: "The native account metadata could not be accessed safely."
        case .metadataCorrupt: "The native account metadata is invalid and has been preserved."
        case .unsupportedMetadataSchema: "The native account metadata uses an unsupported version and has been preserved."
        }
    }
}

/// An origin, not a base path. Wire issuers must already have this exact spelling.
public struct NativeIssuer: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public var url: URL { URL(string: rawValue)! }
    public var description: String { rawValue }
    public var authority: String { String(rawValue.dropFirst(rawValue.hasPrefix("https://") ? 8 : 7)) }

    public init(_ rawValue: String) throws {
        guard rawValue.utf8.count <= 2048, rawValue == rawValue.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.contains("%"), rawValue.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 }),
              let components = URLComponents(string: rawValue), let scheme = components.scheme,
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil,
              let host = components.host, !host.isEmpty, host == host.lowercased(), !host.hasSuffix("."),
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)),
              components.port != (scheme == "https" ? 443 : 80),
              components.port.map({ (1...65535).contains($0) }) ?? true,
              let url = components.url, url.absoluteString == rawValue,
              rawValue == "\(scheme)://\(host)\(components.port.map { ":\($0)" } ?? "")"
        else { throw NativeIdentityError.invalidIssuer }
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws { try self.init(decoder.singleValueContainer().decode(String.self)) }
    public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }
    public func endpoint(_ path: String) -> URL { URL(string: rawValue + path)! }
}

public enum NativeCapability: String, Codable, CaseIterable, Sendable {
    case identityRead = "identity.read"
    case capabilitiesRead = "capabilities.read"
    case sessionRevoke = "session.revoke"
}

public struct NativeAccount: Codable, Equatable, Sendable {
    public let ownerId: String
    public let displayName: String
    public let email: String
    public let organizationId: String?

    public init(ownerId: String, displayName: String, email: String, organizationId: String? = nil) throws {
        guard Self.valid(ownerId, maximum: 256), Self.valid(displayName, maximum: 256),
              Self.valid(email, maximum: 320), organizationId.map({ Self.valid($0, maximum: 256) }) ?? true
        else { throw NativeIdentityError.invalidResponse }
        self.ownerId = ownerId; self.displayName = displayName; self.email = email; self.organizationId = organizationId
    }

    public func validate() throws {
        _ = try Self(ownerId: ownerId, displayName: displayName, email: email, organizationId: organizationId)
    }

    private static func valid(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximum && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

public struct NativeAccountKey: Hashable, Codable, Sendable {
    public let issuer: NativeIssuer
    public let ownerId: String
    public init(issuer: NativeIssuer, ownerId: String) { self.issuer = issuer; self.ownerId = ownerId }
}

public struct NativeCredentialKey: Hashable, Sendable {
    public let account: NativeAccountKey
    public let sessionId: UUID
    public init(account: NativeAccountKey, sessionId: UUID) { self.account = account; self.sessionId = sessionId }
}

public enum NativeHostedConsentScope: String, Sendable {
    case vaultSync = "vault-sync-v1"
    case share = "share-v1"
    case chatSync = "chat-sync-v1"
    case deviceLink = "device-link-v1"

    static func validated(single: Self?, multiple: Set<Self>) throws -> Set<Self> {
        if let single {
            guard multiple.isEmpty else { throw NativeIdentityError.invalidResponse }
            return [single]
        }
        guard multiple.count <= 1 || multiple.isSubset(of: [.vaultSync, .chatSync, .deviceLink]) else {
            throw NativeIdentityError.invalidResponse
        }
        return multiple
    }
}

public struct NativeSession: Codable, Equatable, Sendable {
    public let issuer: NativeIssuer
    public let sessionId: UUID
    public let account: NativeAccount
    public let expiresAt: Date
    public let capabilities: [NativeCapability]
    public static let vaultSyncCapability = NativeHostedConsentScope.vaultSync.rawValue
    public static let shareCapability = NativeHostedConsentScope.share.rawValue
    public static let chatSyncCapability = NativeHostedConsentScope.chatSync.rawValue
    public static let deviceLinkCapability = NativeHostedConsentScope.deviceLink.rawValue
    public static let deviceLinkRavenCapability = "device-link-raven-v1"
    public fileprivate(set) var consentScopes: Set<NativeHostedConsentScope> = []
    public var consentScope: NativeHostedConsentScope? { consentScopes.count == 1 ? consentScopes.first : nil }
    public var hasVaultSyncConsent: Bool { consentScopes.contains(.vaultSync) }
    public var hasShareConsent: Bool { consentScopes.contains(.share) }
    public var hasChatSyncConsent: Bool { consentScopes.contains(.chatSync) }
    public var hasDeviceLinkConsent: Bool { consentScopes.contains(.deviceLink) }
    private enum CodingKeys: String, CodingKey { case issuer, sessionId, account, expiresAt, capabilities }
    public var key: NativeAccountKey { NativeAccountKey(issuer: issuer, ownerId: account.ownerId) }
    public var credentialKey: NativeCredentialKey { NativeCredentialKey(account: key, sessionId: sessionId) }

    public init(issuer: NativeIssuer, sessionId: UUID, account: NativeAccount, expiresAt: Date, capabilities: [NativeCapability],
                consentScope: NativeHostedConsentScope? = nil,
                consentScopes: Set<NativeHostedConsentScope> = []) throws {
        try account.validate()
        let uniqueCapabilities = Set(capabilities)
        guard expiresAt.timeIntervalSince1970.isFinite, uniqueCapabilities.count == capabilities.count,
              Set(NativeCapability.allCases).isSubset(of: uniqueCapabilities) else { throw NativeIdentityError.invalidResponse }
        self.issuer = issuer; self.sessionId = sessionId; self.account = account
        self.expiresAt = expiresAt; self.capabilities = capabilities
        self.consentScopes = try NativeHostedConsentScope.validated(single: consentScope, multiple: consentScopes)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode([String].self, forKey: .capabilities)
        guard Set(raw).count == raw.count else { throw NativeIdentityError.invalidResponse }
        try self.init(
            issuer: try container.decode(NativeIssuer.self, forKey: .issuer),
            sessionId: try container.decode(UUID.self, forKey: .sessionId),
            account: try container.decode(NativeAccount.self, forKey: .account),
            expiresAt: try container.decode(Date.self, forKey: .expiresAt),
            capabilities: raw.compactMap(NativeCapability.init(rawValue:))
        )
    }

    public func validate() throws {
        _ = try Self(issuer: issuer, sessionId: sessionId, account: account, expiresAt: expiresAt, capabilities: capabilities,
                     consentScopes: consentScopes)
    }
}

/// Deliberately not Codable: a grant/token cannot enter the metadata document.
public struct NativeAccessToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String
    public var description: String { "[redacted native credential]" }
    public var debugDescription: String { description }
    public init(_ rawValue: String) throws {
        guard rawValue.hasPrefix("fna1_"), NativeAuthValidation.isBase64URL(String(rawValue.dropFirst(5)), count: 43)
        else { throw NativeIdentityError.invalidSecret }
        self.rawValue = rawValue
    }
}

public struct NativeSessionGrant: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let session: NativeSession
    public let accessToken: NativeAccessToken
    public let refreshCredential: NativeRefreshCredential?
    public var credentials: NativeSessionCredentials { NativeSessionCredentials(accessToken: accessToken, refreshCredential: refreshCredential) }
    public init(session: NativeSession, accessToken: NativeAccessToken, refreshCredential: NativeRefreshCredential? = nil) {
        self.session = session; self.accessToken = accessToken; self.refreshCredential = refreshCredential
    }
    public var description: String { "NativeSessionGrant([redacted])" }
    public var debugDescription: String { description }
}

public struct NativeStoredAccount: Codable, Equatable, Sendable {
    public let session: NativeSession
    public var key: NativeAccountKey { session.key }
    public init(session: NativeSession) {
        var persisted = session
        persisted.consentScopes = []
        self.session = persisted
    }
}

public struct NativeCapabilityDescriptor: Equatable, Sendable {
    public let issuer: NativeIssuer
    public let capabilities: [NativeCapability]
    public let refreshSupported: Bool
    public let advertisesDeviceLink: Bool
    public let advertisesDeviceLinkRaven: Bool
    public let advertisesInstallationID: Bool
    public init(issuer: NativeIssuer, capabilities: [NativeCapability], refreshSupported: Bool = false,
                advertisesDeviceLink: Bool = false, advertisesDeviceLinkRaven: Bool = false, advertisesInstallationID: Bool = false) {
        self.issuer = issuer; self.capabilities = capabilities; self.refreshSupported = refreshSupported
        self.advertisesDeviceLink = advertisesDeviceLink
        self.advertisesDeviceLinkRaven = advertisesDeviceLinkRaven
        self.advertisesInstallationID = advertisesInstallationID
    }
}

/// Deliberately not Codable: refresh credentials belong only in Keychain.
public struct NativeRefreshCredential: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let rawValue: String
    public let expiresAt: Date
    public var description: String { "[redacted native refresh credential]" }
    public var debugDescription: String { description }
    public init(_ rawValue: String, expiresAt: Date) throws {
        guard rawValue.hasPrefix("fnr1_"), NativeAuthValidation.isBase64URL(String(rawValue.dropFirst(5)), count: 43),
              expiresAt.timeIntervalSince1970.isFinite, expiresAt.timeIntervalSince1970 > 0 else { throw NativeIdentityError.invalidSecret }
        self.rawValue = rawValue; self.expiresAt = expiresAt
    }
}

public struct NativeSessionCredentials: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accessToken: NativeAccessToken
    public let refreshCredential: NativeRefreshCredential?
    public init(accessToken: NativeAccessToken, refreshCredential: NativeRefreshCredential? = nil) {
        self.accessToken = accessToken; self.refreshCredential = refreshCredential
    }
    public var description: String { "NativeSessionCredentials([redacted])" }
    public var debugDescription: String { description }
}

public enum NativeAuthValidation {
    public static func isBase64URL(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
    public static func isVerifier(_ value: String) -> Bool {
        (43...128).contains(value.utf8.count) && value.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95, 126].contains($0) }
    }
}
