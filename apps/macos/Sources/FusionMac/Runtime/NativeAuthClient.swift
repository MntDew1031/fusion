import Foundation
import FusionCore

protocol NativeAuthClient: Sendable {
    func start(_ attempt: NativeAuthAttempt) async throws -> NativeAuthStart
    func exchange(start: NativeAuthStart, code: String, attempt: NativeAuthAttempt) async throws -> NativeSessionGrant
    func session(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeSession
    func cancel(start: NativeAuthStart, attempt: NativeAuthAttempt) async throws
    func revoke(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws
    func capabilities(issuer: NativeIssuer) async throws -> NativeCapabilityDescriptor
    func refresh(session: NativeSession, credential: NativeRefreshCredential) async throws -> NativeSessionGrant
}

extension NativeAuthClient {
    func refresh(session: NativeSession, credential: NativeRefreshCredential) async throws -> NativeSessionGrant {
        throw NativeIdentityError.invalidProtocol
    }
}

struct NativeHTTPResult: Sendable {
    let statusCode: Int
    let url: URL
    let mimeType: String?
    let data: Data
    let retryAfter: String?
    let ravenIdentityVersion: String?

    init(statusCode: Int, url: URL, mimeType: String?, data: Data, retryAfter: String? = nil,
         ravenIdentityVersion: String? = nil) {
        self.statusCode = statusCode
        self.url = url
        self.mimeType = mimeType
        self.data = data
        self.retryAfter = retryAfter
        self.ravenIdentityVersion = ravenIdentityVersion
    }
}

protocol NativeHTTPTransport: Sendable {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult
    /// A request for a routed model provider. The gate must pass on the open
    /// connection before the first byte is written.
    func send(_ request: URLRequest, maximumResponseBytes: Int, gate: @escaping NativeRouteGate) async throws -> NativeHTTPResult
}

extension NativeHTTPTransport {
    /// A transport that cannot run the check on its own open socket sends nothing.
    func send(_ request: URLRequest, maximumResponseBytes: Int, gate: @escaping NativeRouteGate) async throws -> NativeHTTPResult {
        throw NativeAwayStateError.unavailable
    }
}

/// The delegate never follows a redirect, even to another HTTPS URL on this issuer.
private final class NativeRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Rate-limit failure for auth start, exchange and refresh endpoints.
/// Keeps the diagnostic closed to HTTP 429 while exposing a bounded server message when provided.
struct NativeAuthRateLimitError: Error, LocalizedError, Equatable, Sendable {
    static let fallbackMessage = "Your Fusion server is busy. Try again in a minute."
    let serverMessage: String?

    var errorDescription: String? { serverMessage ?? Self.fallbackMessage }
}

/// The refresh credential was refused. A lost rotation reply can produce this response.
struct NativeRefreshGrantRefused: Error, Sendable {}

/// A complete response identified a session other than the one being verified.
struct NativeSessionIdentityMismatch: Error, Sendable {}

/// Numeric response status plus a closed fallback for callers that do not opt in.
private struct NativeHTTPResponseFailure: Error, Sendable {
    let status: Int
    let reason: NativeIdentityError
}

final class CookieFreeNativeHTTPTransport: NativeHTTPTransport, @unchecked Sendable {
    // Leave room for the server's 15s upstream check and 2s database wait while
    // retaining a finite wall-clock resource budget, including a trickle body.
    static let requestTimeout: TimeInterval = 25
    static let resourceTimeout: TimeInterval = 30
    private let session: URLSession
    private let reportsHTTPStatus: Bool

    /// A caller may lengthen only its own bounded request. The default remains
    /// the short identity/network budget used by ordinary auth and discovery.
    init(
        configuration: URLSessionConfiguration = .ephemeral,
        reportsHTTPStatus: Bool = false,
        requestTimeout: TimeInterval = CookieFreeNativeHTTPTransport.requestTimeout,
        resourceTimeout: TimeInterval = CookieFreeNativeHTTPTransport.resourceTimeout
    ) {
        self.reportsHTTPStatus = reportsHTTPStatus
        session = URLSession(
            configuration: Self.makeConfiguration(
                from: configuration,
                requestTimeout: requestTimeout,
                resourceTimeout: resourceTimeout
            ),
            delegate: NativeRedirectDelegate(),
            delegateQueue: nil
        )
    }

    static func makeConfiguration(
        from configuration: URLSessionConfiguration,
        requestTimeout: TimeInterval = CookieFreeNativeHTTPTransport.requestTimeout,
        resourceTimeout: TimeInterval = CookieFreeNativeHTTPTransport.resourceTimeout
    ) -> URLSessionConfiguration {
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        return configuration
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let response = response as? HTTPURLResponse, let url = response.url else { throw NativeIdentityError.invalidResponse }
            if (300...399).contains(response.statusCode) {
                throw responseFailure(.redirectRejected, status: response.statusCode)
            }
            guard response.expectedContentLength <= Int64(maximumResponseBytes) else { throw responseFailure(.responseTooLarge, status: response.statusCode) }
            var data = Data()
            for try await byte in bytes {
                try Task.checkCancellation()
                guard data.count < maximumResponseBytes else { throw responseFailure(.responseTooLarge, status: response.statusCode) }
                data.append(byte)
            }
            try Task.checkCancellation()
            return NativeHTTPResult(statusCode: response.statusCode, url: url, mimeType: response.mimeType, data: data,
                                    retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
                                    ravenIdentityVersion: response.value(forHTTPHeaderField: NativeAccountRavenIdentity.versionHeader))
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as NativeHTTPResponseFailure {
            throw failure
        } catch let error as NativeIdentityError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw NativeIdentityError.transportUnavailable
        }
    }

    private func responseFailure(_ reason: NativeIdentityError, status: Int) -> any Error {
        if reportsHTTPStatus { return NativeHTTPResponseFailure(status: status, reason: reason) }
        return reason
    }
}

struct URLSessionNativeAuthClient: NativeAuthClient {
    static let maximumResponseBytes = 65_536
    private let transport: any NativeHTTPTransport
    private let now: @Sendable () -> Date

    init(transport: any NativeHTTPTransport = CookieFreeNativeHTTPTransport(reportsHTTPStatus: true), now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport; self.now = now
    }

    func start(_ attempt: NativeAuthAttempt) async throws -> NativeAuthStart {
        guard try NativePKCE.challenge(for: attempt.codeVerifier) == attempt.codeChallenge else { throw NativeIdentityError.invalidSecret }
        var payload: [String: Any] = [
            "protocolVersion": 1, "state": attempt.state, "codeChallenge": attempt.codeChallenge, "codeChallengeMethod": "S256"
        ]
        if let installationID = attempt.installationID { payload["installationId"] = installationID.uuidString.lowercased() }
        if attempt.consentScopes.contains(.deviceLink) { payload["client"] = "macos" }
        if let scope = attempt.consentScope { payload["scope"] = scope.rawValue }
        else if !attempt.consentScopes.isEmpty { payload["scopes"] = attempt.consentScopes.map(\.rawValue).sorted() }
        let data = try await request(issuer: attempt.issuer, path: "/api/native/v1/auth/start", method: "POST", body: payload)
        let object = try json(data, keys: ["protocolVersion", "issuer", "transactionId", "authorizationUrl", "expiresAt"])
        try envelope(object, issuer: attempt.issuer)
        guard let transaction = string(object, "transactionId").flatMap(UUID.init(uuidString:)),
              let authorizationURL = string(object, "authorizationUrl").flatMap(URL.init(string:)) else { throw NativeIdentityError.invalidResponse }
        return try NativeAuthStart(issuer: attempt.issuer, transactionId: transaction, authorizationURL: authorizationURL,
                                   expiresAt: expiry(object, maximumLifetime: 300))
    }

    func exchange(start: NativeAuthStart, code: String, attempt: NativeAuthAttempt) async throws -> NativeSessionGrant {
        guard start.issuer == attempt.issuer, start.expiresAt > now(), NativeAuthValidation.isBase64URL(code, count: 43),
              try NativePKCE.challenge(for: attempt.codeVerifier) == attempt.codeChallenge else { throw NativeIdentityError.invalidCallback }
        let data = try await request(issuer: attempt.issuer, path: "/api/native/v1/auth/exchange", method: "POST", body: [
            "protocolVersion": 1, "transactionId": start.transactionId.uuidString.lowercased(), "code": code, "codeVerifier": attempt.codeVerifier
        ])
        do { return try decodeGrant(data, issuer: attempt.issuer) }
        catch { throw NativeAuthStatus.http(200) }
    }

    func refresh(session: NativeSession, credential: NativeRefreshCredential) async throws -> NativeSessionGrant {
        guard credential.expiresAt > now() else { throw NativeIdentityError.expired }
        let data = try await request(issuer: session.issuer, path: "/api/native/v1/auth/refresh", method: "POST", body: [
            "protocolVersion": 1, "sessionId": session.sessionId.uuidString.lowercased(), "refreshToken": credential.rawValue
        ])
        let grant = try decodeGrant(data)
        guard grant.refreshCredential != nil else { throw NativeIdentityError.invalidResponse }
        guard grant.session.credentialKey == session.credentialKey,
              grant.session.account.organizationId == session.account.organizationId
        else { throw NativeSessionIdentityMismatch() }
        return grant
    }

    func session(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws -> NativeSession {
        let data = try await request(issuer: issuer, path: "/api/native/v1/session", method: "GET", token: accessToken)
        let session = try decodeSession(json(data, keys: Self.sessionKeys))
        guard session.issuer == issuer else { throw NativeSessionIdentityMismatch() }
        return session
    }

    func cancel(start: NativeAuthStart, attempt: NativeAuthAttempt) async throws {
        guard start.issuer == attempt.issuer else { throw NativeIdentityError.invalidCallback }
        _ = try await request(issuer: attempt.issuer, path: "/api/native/v1/auth/cancel", method: "POST", body: [
            "protocolVersion": 1, "transactionId": start.transactionId.uuidString.lowercased(), "codeVerifier": attempt.codeVerifier
        ], expectedStatus: 204)
    }

    func revoke(issuer: NativeIssuer, accessToken: NativeAccessToken) async throws {
        _ = try await request(issuer: issuer, path: "/api/native/v1/session", method: "DELETE", token: accessToken, expectedStatus: 204)
    }

    func capabilities(issuer: NativeIssuer) async throws -> NativeCapabilityDescriptor {
        let data = try await request(issuer: issuer, path: "/api/native/v1/capabilities", method: "GET")
        let object = try json(data, keys: ["protocolVersion", "issuer", "supportedProtocolVersions", "authentication", "capabilities"])
        try envelope(object, issuer: issuer)
        guard let versions = object["supportedProtocolVersions"] as? [NSNumber], versions.count == 1, integerOne(versions[0]),
              let authentication = object["authentication"] as? [String: Any], Set(authentication.keys) == ["method", "refreshSupported"],
              authentication["method"] as? String == "browser-pkce-broker",
              let refresh = authentication["refreshSupported"] as? NSNumber, CFGetTypeID(refresh) == CFBooleanGetTypeID()
        else { throw NativeIdentityError.invalidProtocol }
        guard let raw = object["capabilities"] as? [String], Set(raw).count == raw.count else {
            throw NativeIdentityError.invalidProtocol
        }
        // Discovery is additive. Only the verified session response can grant a service.
        let identity = raw.compactMap(NativeCapability.init(rawValue:))
        guard Set(NativeCapability.allCases).isSubset(of: identity) else {
            throw NativeIdentityError.invalidProtocol
        }
        return NativeCapabilityDescriptor(issuer: issuer, capabilities: identity, refreshSupported: refresh.boolValue,
                                          advertisesDeviceLink: raw.contains(NativeSession.deviceLinkCapability),
                                          advertisesDeviceLinkRaven: raw.contains(NativeSession.deviceLinkRavenCapability),
                                          advertisesInstallationID: raw.contains("native-installation-id-v1"))
    }

    private func request(issuer: NativeIssuer, path: String, method: String, body: [String: Any]? = nil,
                         token: NativeAccessToken? = nil, expectedStatus: Int = 200) async throws -> Data {
        let reportsStatus = path == "/api/native/v1/auth/exchange" || path == "/api/native/v1/auth/cancel"
            || (path == "/api/native/v1/session" && method == "DELETE")
        var request = URLRequest(url: issuer.endpoint(path), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: CookieFreeNativeHTTPTransport.requestTimeout)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Native-Protocol")
        request.setValue("1", forHTTPHeaderField: "X-Fusion-Native-Refresh")
        request.setValue("workos", forHTTPHeaderField: "X-Fusion-Native-Refresh-Window")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue("Bearer " + token.rawValue, forHTTPHeaderField: "Authorization") }
        let result: NativeHTTPResult
        do { result = try await transport.send(request, maximumResponseBytes: Self.maximumResponseBytes) }
        catch is CancellationError { throw CancellationError() }
        catch let failure as NativeHTTPResponseFailure {
            if reportsStatus { throw NativeAuthStatus.http(failure.status) }
            if path == "/api/native/v1/capabilities", failure.reason == .redirectRejected { throw NativeIdentityError.nativeSignInUnsupported }
            throw failure.reason
        }
        catch let error as NativeIdentityError {
            if path == "/api/native/v1/capabilities", error == .redirectRejected {
                throw NativeIdentityError.nativeSignInUnsupported
            }
            throw error
        }
        catch { throw NativeIdentityError.transportUnavailable }
        try Task.checkCancellation()
        guard result.data.count <= Self.maximumResponseBytes else {
            if reportsStatus { throw NativeAuthStatus.http(result.statusCode) }
            throw NativeIdentityError.responseTooLarge
        }
        guard result.url == request.url else {
            if reportsStatus { throw NativeAuthStatus.http(result.statusCode) }
            throw NativeIdentityError.redirectRejected
        }
        if path == "/api/native/v1/capabilities",
           (300...399).contains(result.statusCode) || ["text/html", "application/xhtml+xml"].contains(result.mimeType?.lowercased() ?? "") {
            throw NativeIdentityError.nativeSignInUnsupported
        }
        if result.statusCode == 429, Self.rateLimitMessagePaths.contains(path) {
            throw NativeAuthRateLimitError(serverMessage: rateLimitMessage(from: result))
        }
        if reportsStatus, result.statusCode != expectedStatus { throw NativeAuthStatus.http(result.statusCode) }
        guard !(300...399).contains(result.statusCode) else { throw NativeIdentityError.redirectRejected }
        if result.statusCode != expectedStatus {
            let isRefresh = path == "/api/native/v1/auth/refresh"
            if isRefresh || path == "/api/native/v1/session" {
                switch (result.statusCode, nonRetryableAuthCode(result)) {
                case (400, "invalid_grant") where isRefresh: throw NativeRefreshGrantRefused()
                case (401, "session_expired"), (401, "session_revoked"), (403, "access_denied"):
                    throw NativeIdentityError.signedOut
                default: break
                }
            }
            throw NativeIdentityError.serverRejected
        }
        if expectedStatus == 204 {
            guard result.data.isEmpty else {
                if reportsStatus { throw NativeAuthStatus.http(result.statusCode) }
                throw NativeIdentityError.invalidResponse
            }
        } else {
            guard result.mimeType?.lowercased() == "application/json" else {
                if reportsStatus { throw NativeAuthStatus.http(result.statusCode) }
                throw NativeIdentityError.invalidResponse
            }
        }
        return result.data
    }

    private func nonRetryableAuthCode(_ result: NativeHTTPResult) -> String? {
        guard [400, 401, 403].contains(result.statusCode), result.mimeType?.lowercased() == "application/json",
              let object = try? json(result.data, keys: ["protocolVersion", "error"]),
              let version = object["protocolVersion"] as? NSNumber, integerOne(version),
              let error = object["error"] as? [String: Any], Set(error.keys) == ["code", "message", "retryable"],
              let code = error["code"] as? String, error["message"] is String,
              let retryable = error["retryable"] as? NSNumber,
              CFGetTypeID(retryable) == CFBooleanGetTypeID(), !retryable.boolValue else { return nil }
        return code
    }

    private static let rateLimitMessagePaths: Set<String> = [
        "/api/native/v1/auth/start",
        "/api/native/v1/auth/exchange",
        "/api/native/v1/auth/refresh",
    ]
    private static let sessionKeys: Set<String> = ["protocolVersion", "issuer", "sessionId", "account", "expiresAt", "capabilities"]

    private func rateLimitMessage(from result: NativeHTTPResult) -> String? {
        guard result.mimeType?.lowercased() == "application/json",
              let object = try? JSONSerialization.jsonObject(with: result.data) as? [String: Any] else {
            return nil
        }
        if let version = object["protocolVersion"] {
            guard let number = version as? NSNumber, integerOne(number) else { return nil }
        }
        let raw: String?
        if let error = object["error"] as? [String: Any], let message = error["message"] as? String {
            raw = message
        } else if let message = object["message"] as? String {
            raw = message
        } else {
            raw = nil
        }
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.utf8.count <= 300,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }
        return trimmed
    }
    private func decodeGrant(_ data: Data, issuer: NativeIssuer? = nil) throws -> NativeSessionGrant {
        let base = Self.sessionKeys.union(["tokenType", "accessToken"])
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys) == base || Set(object.keys) == base.union(["refreshToken", "refreshExpiresAt"]),
              string(object, "tokenType") == "Bearer", let token = string(object, "accessToken") else { throw NativeIdentityError.invalidResponse }
        let session = try decodeSession(object, issuer: issuer)
        var refresh: NativeRefreshCredential?
        if let raw = string(object, "refreshToken") {
            var expiryObject = object; expiryObject["expiresAt"] = object["refreshExpiresAt"]
            let deadline = try expiry(expiryObject, maximumLifetime: nil)
            guard deadline >= session.expiresAt else { throw NativeIdentityError.invalidResponse }
            refresh = try NativeRefreshCredential(raw, expiresAt: deadline)
        } else if object["refreshToken"] != nil { throw NativeIdentityError.invalidResponse }
        return try NativeSessionGrant(session: session, accessToken: NativeAccessToken(token), refreshCredential: refresh)
    }
    private func decodeSession(_ object: [String: Any], issuer: NativeIssuer? = nil) throws -> NativeSession {
        guard let origin = issuer ?? string(object, "issuer").flatMap({ try? NativeIssuer($0) })
        else { throw NativeIdentityError.invalidProtocol }
        try envelope(object, issuer: origin)
        guard let id = string(object, "sessionId").flatMap(UUID.init(uuidString:)),
              let account = object["account"] as? [String: Any],
              Set(account.keys).isSubset(of: ["ownerId", "displayName", "email", "organizationId"]),
              let ownerId = string(account, "ownerId"), let name = string(account, "displayName"), let email = string(account, "email"),
              account["organizationId"] == nil || account["organizationId"] is NSNull || account["organizationId"] is String
        else { throw NativeIdentityError.invalidResponse }
        let capabilities = try decodeCapabilities(object, allowScope: true)
        return try NativeSession(issuer: origin, sessionId: id,
            account: NativeAccount(ownerId: ownerId, displayName: name, email: email,
                                   organizationId: account["organizationId"] as? String),
            expiresAt: expiry(object, maximumLifetime: 900), capabilities: capabilities.identity,
            consentScopes: capabilities.scopes)
    }
    private func decodeCapabilities(_ object: [String: Any], allowScope: Bool = false) throws
    -> (identity: [NativeCapability], scopes: Set<NativeHostedConsentScope>) {
        guard let raw = object["capabilities"] as? [String], Set(raw).count == raw.count else {
            throw NativeIdentityError.invalidProtocol
        }
        let scopes = raw.compactMap(NativeHostedConsentScope.init(rawValue:))
        guard (allowScope || scopes.isEmpty),
              scopes.count <= 1 || Set(scopes).isSubset(of: [.chatSync, .vaultSync, .deviceLink]) else {
            throw NativeIdentityError.invalidProtocol
        }
        let identity = raw.filter { NativeHostedConsentScope(rawValue: $0) == nil }
        let values = identity.compactMap(NativeCapability.init(rawValue:))
        guard Set(NativeCapability.allCases).isSubset(of: values) else { throw NativeIdentityError.invalidProtocol }
        return (values, Set(scopes))
    }
    private func envelope(_ object: [String: Any], issuer: NativeIssuer) throws {
        guard let version = object["protocolVersion"] as? NSNumber, integerOne(version),
              string(object, "issuer") == issuer.rawValue else { throw NativeIdentityError.invalidProtocol }
    }
    private func expiry(_ object: [String: Any], maximumLifetime: TimeInterval?) throws -> Date {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let raw = string(object, "expiresAt"), raw.utf8.count <= 40, let date = formatter.date(from: raw) else { throw NativeIdentityError.invalidResponse }
        let remaining = date.timeIntervalSince(now())
        guard remaining.isFinite, remaining > 0 else { throw NativeIdentityError.expired }
        if let maximumLifetime { guard remaining <= maximumLifetime + 30 else { throw NativeIdentityError.invalidResponse } }
        return date
    }
    private func json(_ data: Data, keys: Set<String>) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], Set(object.keys) == keys else { throw NativeIdentityError.invalidResponse }
        return object
    }
    private func string(_ object: [String: Any], _ key: String) -> String? { object[key] as? String }
    private func integerOne(_ number: NSNumber) -> Bool { CFGetTypeID(number) != CFBooleanGetTypeID() && number.doubleValue == 1 }
}
