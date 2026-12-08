import Foundation
import FusionCore

/// Fixed diagnostics only; OAuth responses and transaction material are private.
enum NativeChatGPTAuthorizationError: Error, Equatable {
    case invalidAttempt, invalidCallback, authorizationDenied, expiredAttempt, replayedCallback
    case invalidIdentity, unsupportedAlgorithm
}

struct NativeChatGPTAccountIdentity: Equatable, Sendable {
    let clientID: String
    let subject: String

    init(clientID: String, subject: String) throws {
        guard Self.valid(clientID, maximum: 256), clientID != "dynamic_agent_client",
              Self.valid(subject, maximum: 512) else { throw NativeChatGPTAuthorizationError.invalidIdentity }
        self.clientID = clientID
        self.subject = subject
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.clientID.utf8.elementsEqual(rhs.clientID.utf8) && lhs.subject.utf8.elementsEqual(rhs.subject.utf8)
    }

    static func valid(_ value: String, maximum: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= maximum &&
            value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }
    }
}

struct NativeChatGPTAuthorizationCode: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let code: String
    let clientID: String
    let codeVerifier: String
    let nonce: String
    let redirectURI: URL
    let expectedIdentity: NativeChatGPTAccountIdentity?
    var description: String { "NativeChatGPTAuthorizationCode([redacted])" }
    var debugDescription: String { description }
}

/// The session actor owns this value and consumes a callback before any exchange await.
struct NativeChatGPTAuthorizationAttempt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let issuer = "https://auth.openai.com"
    static let scopes = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    let hostID: String
    let redirectURI: URL
    let state: String
    let nonce: String
    let codeVerifier: String
    let codeChallenge: String
    let expectedIdentity: NativeChatGPTAccountIdentity?
    let expiresAt: Date
    private let deadline: ContinuousClock.Instant
    private var consumed = false
    var isConsumed: Bool { consumed }
    var description: String { "NativeChatGPTAuthorizationAttempt([redacted])" }
    var debugDescription: String { description }

    static func make(hostID: String, redirectURI: URL,
                     expectedIdentity: NativeChatGPTAccountIdentity? = nil, now: Date = Date(),
                     instant: ContinuousClock.Instant = .now) throws -> Self {
        let issuer = try NativeIssuer(Self.issuer)
        let pkce = try NativePKCE.makeAttempt(issuer: issuer)
        let nonce = try NativePKCE.makeAttempt(issuer: issuer).state
        return try Self(hostID: hostID, redirectURI: redirectURI, state: pkce.state, nonce: nonce,
                        codeVerifier: pkce.codeVerifier, expectedIdentity: expectedIdentity,
                        expiresAt: now.addingTimeInterval(300), instant: instant)
    }

    init(hostID: String, redirectURI: URL, state: String, nonce: String, codeVerifier: String,
         expectedIdentity: NativeChatGPTAccountIdentity? = nil, expiresAt: Date,
         instant: ContinuousClock.Instant = .now) throws {
        guard hostID.hasPrefix("urn:uuid:"), let uuid = UUID(uuidString: String(hostID.dropFirst(9))),
              uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2,
              Self.callbackComponents(redirectURI, queryAllowed: false) != nil,
              NativeAuthValidation.isBase64URL(state, count: 43), NativeAuthValidation.isBase64URL(nonce, count: 43),
              !state.utf8.elementsEqual(nonce.utf8), !state.utf8.elementsEqual(codeVerifier.utf8),
              !nonce.utf8.elementsEqual(codeVerifier.utf8), expiresAt.timeIntervalSince1970.isFinite else {
            throw NativeChatGPTAuthorizationError.invalidAttempt
        }
        self.hostID = hostID; self.redirectURI = redirectURI; self.state = state; self.nonce = nonce
        self.codeVerifier = codeVerifier; codeChallenge = try NativePKCE.challenge(for: codeVerifier)
        self.expectedIdentity = expectedIdentity; self.expiresAt = expiresAt
        deadline = instant.advanced(by: .seconds(300))
    }

    func authorizationURL() throws -> URL {
        guard !consumed else { throw NativeChatGPTAuthorizationError.replayedCallback }
        var components = URLComponents(string: Self.issuer + "/api/accounts/authorize")!
        var items = [
            URLQueryItem(name: "client_id", value: expectedIdentity?.clientID ?? "dynamic_agent_client"),
            URLQueryItem(name: "ext_agent_host_id", value: hostID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
            URLQueryItem(name: "scope", value: Self.scopes),
            URLQueryItem(name: "resource", value: "https://api.openai.com/v1"),
            URLQueryItem(name: "state", value: state), URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "code_challenge", value: codeChallenge)
        ]
        if expectedIdentity == nil { items.append(URLQueryItem(name: "agent_name_hint", value: "Fusion")) }
        components.queryItems = items
        guard let url = components.url else { throw NativeChatGPTAuthorizationError.invalidAttempt }
        return url
    }

    mutating func consumeCallback(_ url: URL, now: Date = Date(),
                                  instant: ContinuousClock.Instant = .now) throws -> NativeChatGPTAuthorizationCode {
        guard !consumed else { throw NativeChatGPTAuthorizationError.replayedCallback }
        guard now.timeIntervalSince1970.isFinite else { throw NativeChatGPTAuthorizationError.invalidAttempt }
        guard expiresAt > now, instant < deadline else {
            consumed = true
            throw NativeChatGPTAuthorizationError.expiredAttempt
        }
        guard let components = Self.callbackComponents(url, queryAllowed: true),
              components.port == URLComponents(url: redirectURI, resolvingAgainstBaseURL: false)?.port,
              let items = components.queryItems, items.count <= 8,
              Set(items.map(\.name)).count == items.count else { throw NativeChatGPTAuthorizationError.invalidCallback }
        let allowed: Set<String> = ["state", "code", "client_id", "scope", "error", "error_description", "error_uri"]
        var fields: [String: String] = [:]
        for item in items {
            guard allowed.contains(item.name), let value = item.value,
                  NativeChatGPTAccountIdentity.valid(value, maximum: 16_384) else { throw NativeChatGPTAuthorizationError.invalidCallback }
            fields[item.name] = value
        }
        guard let returnedState = fields["state"], returnedState.utf8.elementsEqual(state.utf8) else {
            throw NativeChatGPTAuthorizationError.invalidCallback
        }
        // Unrelated loopback requests cannot invalidate the legitimate browser callback.
        consumed = true
        if fields["error"] != nil {
            guard fields["code"] == nil else { throw NativeChatGPTAuthorizationError.invalidCallback }
            throw NativeChatGPTAuthorizationError.authorizationDenied
        }
        guard fields["error_description"] == nil, fields["error_uri"] == nil,
              let code = fields["code"], let clientID = fields["client_id"] ?? expectedIdentity?.clientID,
              NativeChatGPTAccountIdentity.valid(clientID, maximum: 256), clientID != "dynamic_agent_client",
              expectedIdentity.map({ $0.clientID.utf8.elementsEqual(clientID.utf8) }) ?? true else {
            throw NativeChatGPTAuthorizationError.invalidCallback
        }
        return NativeChatGPTAuthorizationCode(code: code, clientID: clientID, codeVerifier: codeVerifier,
            nonce: nonce, redirectURI: redirectURI, expectedIdentity: expectedIdentity)
    }

    private static func callbackComponents(_ url: URL, queryAllowed: Bool) -> URLComponents? {
        guard url.absoluteString.utf8.count <= 32_768,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "http", components.host == "127.0.0.1", components.user == nil,
              components.password == nil, let port = components.port, (1...65535).contains(port),
              components.percentEncodedPath == "/auth/callback", components.fragment == nil,
              queryAllowed || components.query == nil else { return nil }
        return components
    }
}
