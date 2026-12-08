import CoreFoundation
import Foundation

/// Fixed errors never carry token endpoint bodies, credentials or authorization URLs.
enum NativeChatGPTSessionError: Error, Equatable {
    case invalidResponse, requestFailed, redirectRejected, unsupportedRefreshTiming
    case staleOperation, unavailable, alreadyActive, refreshUncertain, cleanupIncomplete
    case tokenRejected, tokenOutcomeUnknown
}

struct NativeChatGPTCredentials: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let verifiedID: NativeChatGPTVerifiedIDToken
    let identityEvidence: NativeChatGPTIdentityEvidence
    let accessToken: String
    let refreshToken: String
    let idToken: String
    let scopes: Set<String>
    let receivedAt: Date
    let expiresAt: Date
    // Retained for protected-record compatibility; it no longer gates expiry-triggered OAuth renewal.
    let hasUnqualifiedRefreshTiming: Bool
    var identity: NativeChatGPTAccountIdentity { verifiedID.identity }
    var description: String { "NativeChatGPTCredentials([redacted])" }
    var debugDescription: String { description }

    fileprivate init(verifiedID: NativeChatGPTVerifiedIDToken, identityEvidence: NativeChatGPTIdentityEvidence, accessToken: String, refreshToken: String,
                     idToken: String, scopes: Set<String>, receivedAt: Date, expiresAt: Date,
                     hasUnqualifiedRefreshTiming: Bool) {
        self.verifiedID = verifiedID; self.identityEvidence = identityEvidence
        self.accessToken = accessToken; self.refreshToken = refreshToken
        self.idToken = idToken; self.scopes = scopes; self.receivedAt = receivedAt; self.expiresAt = expiresAt
        self.hasUnqualifiedRefreshTiming = hasUnqualifiedRefreshTiming
    }

    /// Historical verification is separate from present access-token expiry and current catalog admission.
    static func restoring(accessToken: String, refreshToken: String, scopes: Set<String>, receivedAt: Date,
                          expiresAt: Date, hasUnqualifiedRefreshTiming: Bool,
                          identityEvidence: NativeChatGPTIdentityEvidence,
                          expectedIdentity: NativeChatGPTAccountIdentity) throws -> Self {
        do {
            let lifetime = expiresAt.timeIntervalSince(receivedAt)
            let required = Set(NativeChatGPTAuthorizationAttempt.scopes.split(separator: " ").map(String.init))
            guard NativeChatGPTCatalogClient.validBearer(accessToken), NativeChatGPTCatalogClient.validBearer(refreshToken),
                  receivedAt.timeIntervalSince1970.isFinite, receivedAt.timeIntervalSince1970 >= 0,
                  expiresAt.timeIntervalSince1970.isFinite, lifetime.isFinite, (1...604_800).contains(lifetime),
                  lifetime.rounded(.towardZero) == lifetime, scopes.sorted().joined(separator: " ").utf8.count <= 4096,
                  required.isSubset(of: scopes), scopes.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy {
                      (0x21...0x7e).contains($0) && $0 != 0x22 && $0 != 0x5c
                  } }) else { throw NativeChatGPTCredentialRecordError.invalidRecord }
            let verified = try identityEvidence.verify(expectedIdentity: expectedIdentity, credentialReceipt: receivedAt)
            return Self(verifiedID: verified, identityEvidence: identityEvidence, accessToken: accessToken,
                refreshToken: refreshToken, idToken: identityEvidence.idToken, scopes: scopes, receivedAt: receivedAt,
                expiresAt: expiresAt, hasUnqualifiedRefreshTiming: hasUnqualifiedRefreshTiming)
        } catch { throw NativeChatGPTCredentialRecordError.invalidRecord }
    }
}

/// Injected transport only: construction does not register an account or activate a connection.
struct NativeChatGPTProtocolClient: Sendable {
    static let discoveryURL = URL(string: "https://auth.openai.com/.well-known/openid-configuration")!
    static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    static let maximumBytes = 256 * 1024
    private let transport: any NativeHTTPTransport
    private let now: @Sendable () -> Date

    init(transport: any NativeHTTPTransport, now: @escaping @Sendable () -> Date = { Date() }) {
        self.transport = transport; self.now = now
    }

    func exchange(_ code: NativeChatGPTAuthorizationCode,
                  cancellation: NativeRuntimeCancellationToken? = nil,
                  beforeTokenOperation: @Sendable () throws -> Void = {}) async throws -> NativeChatGPTCredentials {
        guard cancellation?.isCancelled != true else { throw CancellationError() }
        let metadata = try await discovery()
        let jwks = try await request(metadata.jwks)
        // This admission point precedes token exchange; after it, retain any late response for cleanup.
        guard cancellation?.isCancelled != true else { throw CancellationError() }
        try beforeTokenOperation()
        do {
            let response = try await request(Self.tokenURL, form: [
                "grant_type": "authorization_code", "client_id": code.clientID, "code": code.code,
                "code_verifier": code.codeVerifier, "redirect_uri": code.redirectURI.absoluteString,
                "resource": "https://api.openai.com/v1"
            ], tokenOperation: true)
            let fields = try Self.object(response)
            guard let token = fields["id_token"] as? String else { throw NativeChatGPTSessionError.invalidResponse }
            let receipt = now()
            let verified = try NativeChatGPTTokenValidation.verifyClaims(token, jwks: jwks, clientID: code.clientID,
                nonce: code.nonce, now: receipt, expectedIdentity: code.expectedIdentity)
            let evidence = NativeChatGPTIdentityEvidence(idToken: token, jwks: jwks, nonce: code.nonce, receivedAt: receipt)
            return try credentials(fields, verified: verified, evidence: evidence, receipt: receipt, previous: nil)
        } catch NativeChatGPTSessionError.tokenRejected { throw NativeChatGPTSessionError.tokenRejected }
        catch { throw NativeChatGPTSessionError.tokenOutcomeUnknown }
    }

    func refresh(_ previous: NativeChatGPTCredentials,
                 beforeTokenOperation: @Sendable () async throws -> Void = {}) async throws -> NativeChatGPTCredentials {
        // SIWC prescribes renewal near expiry; do not guess timing from an undefined response extension.
        guard now() >= previous.expiresAt else { throw NativeChatGPTSessionError.unavailable }
        let metadata = try await discovery()
        let jwks = try await request(metadata.jwks)
        let started = now()
        try await beforeTokenOperation()
        do {
            let response = try await request(Self.tokenURL, form: [
                "grant_type": "refresh_token", "client_id": previous.identity.clientID,
                "refresh_token": previous.refreshToken, "resource": "https://api.openai.com/v1"
            ], tokenOperation: true)
            let receipt = now(), fields = try Self.object(response)
            let verified: NativeChatGPTVerifiedIDToken
            var evidence = previous.identityEvidence
            if let raw = fields["id_token"] {
                guard let token = raw as? String else { throw NativeChatGPTSessionError.invalidResponse }
                verified = try NativeChatGPTTokenValidation.verifyRefresh(token, jwks: jwks,
                    original: previous.verifiedID, refreshStartedAt: started, now: receipt)
                evidence = evidence.refreshed(idToken: token, jwks: jwks, startedAt: started, receivedAt: receipt)
            } else { verified = previous.verifiedID }
            return try credentials(fields, verified: verified, evidence: evidence, receipt: receipt, previous: previous)
        } catch NativeChatGPTSessionError.tokenRejected { throw NativeChatGPTSessionError.tokenRejected }
        catch { throw NativeChatGPTSessionError.tokenOutcomeUnknown }
    }

    func revoke(_ credentials: NativeChatGPTCredentials,
                beforeTokenOperation: @Sendable () throws -> Void = {}) async throws {
        let metadata = try await discovery()
        try beforeTokenOperation()
        _ = try await request(metadata.revocation, form: ["token": credentials.refreshToken,
            "token_type_hint": "refresh_token", "client_id": credentials.identity.clientID], emptySuccess: true)
    }

    private func discovery() async throws -> (jwks: URL, revocation: URL) {
        let object = try Self.object(await request(Self.discoveryURL))
        guard object["issuer"] as? String == NativeChatGPTAuthorizationAttempt.issuer,
              object["authorization_endpoint"] as? String == "https://auth.openai.com/api/accounts/authorize",
              object["token_endpoint"] as? String == Self.tokenURL.absoluteString,
              let jwks = Self.issuerURL(object["jwks_uri"]),
              let revocation = Self.issuerURL(object["revocation_endpoint"]) else {
            throw NativeChatGPTSessionError.invalidResponse
        }
        return (jwks, revocation)
    }

    private func credentials(_ fields: [String: Any], verified: NativeChatGPTVerifiedIDToken, evidence: NativeChatGPTIdentityEvidence, receipt: Date,
                             previous: NativeChatGPTCredentials?) throws -> NativeChatGPTCredentials {
        guard fields["token_type"] as? String == "Bearer",
              let access = fields["access_token"] as? String, NativeChatGPTCatalogClient.validBearer(access),
              let refresh = fields["refresh_token"] as? String, NativeChatGPTCatalogClient.validBearer(refresh),
              let seconds = fields["expires_in"] as? NSNumber, CFGetTypeID(seconds) != CFBooleanGetTypeID(),
              seconds.doubleValue.isFinite, seconds.doubleValue.rounded(.towardZero) == seconds.doubleValue,
              (1...604_800).contains(seconds.doubleValue), receipt.timeIntervalSince1970.isFinite else {
            throw NativeChatGPTSessionError.invalidResponse
        }
        let scopes: Set<String>
        if let raw = fields["scope"] {
            guard let scope = raw as? String, scope.utf8.count <= 4096 else { throw NativeChatGPTSessionError.invalidResponse }
            let values = scope.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            guard values.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (0x21...0x7e).contains($0) && $0 != 0x22 && $0 != 0x5c } }),
                  Set(values).count == values.count else { throw NativeChatGPTSessionError.invalidResponse }
            scopes = Set(values)
        } else if let previous { scopes = previous.scopes }
        else { throw NativeChatGPTSessionError.invalidResponse }
        let required = Set(NativeChatGPTAuthorizationAttempt.scopes.split(separator: " ").map(String.init))
        guard required.isSubset(of: scopes), previous.map({ $0.identity == verified.identity }) ?? true,
              let idToken = fields["id_token"] as? String ?? previous?.idToken else { throw NativeChatGPTSessionError.invalidResponse }
        return NativeChatGPTCredentials(verifiedID: verified, identityEvidence: evidence, accessToken: access, refreshToken: refresh,
            idToken: idToken, scopes: scopes, receivedAt: receipt, expiresAt: receipt.addingTimeInterval(seconds.doubleValue),
            hasUnqualifiedRefreshTiming: false)
    }

    private func request(_ url: URL, form: [String: String]? = nil, emptySuccess: Bool = false, tokenOperation: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: CookieFreeNativeHTTPTransport.requestTimeout)
        request.httpMethod = form == nil ? "GET" : "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let form {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            request.httpBody = Data(form.keys.sorted().map { key in
                key.addingPercentEncoding(withAllowedCharacters: allowed)! + "=" + form[key]!.addingPercentEncoding(withAllowedCharacters: allowed)!
            }.joined(separator: "&").utf8)
        }
        let result: NativeHTTPResult
        do { result = try await transport.send(request, maximumResponseBytes: Self.maximumBytes) }
        catch is CancellationError { throw CancellationError() }
        catch { throw NativeChatGPTSessionError.requestFailed }
        try Task.checkCancellation()
        guard result.url == url, !(300...399).contains(result.statusCode) else { throw NativeChatGPTSessionError.redirectRejected }
        if tokenOperation, result.statusCode == 400, result.mimeType?.lowercased() == "application/json",
           let fields = try? Self.object(result.data), let error = fields["error"] as? String,
           ["invalid_grant", "invalid_client", "invalid_request", "unauthorized_client", "unsupported_grant_type", "invalid_scope"].contains(error) {
            throw NativeChatGPTSessionError.tokenRejected
        }
        guard result.statusCode == 200, result.data.count <= Self.maximumBytes else { throw NativeChatGPTSessionError.requestFailed }
        if emptySuccess && result.data.isEmpty { return result.data }
        guard result.mimeType?.lowercased() == "application/json", !emptySuccess else { throw NativeChatGPTSessionError.invalidResponse }
        return result.data
    }

    private static func issuerURL(_ value: Any?) -> URL? {
        guard let raw = value as? String, raw.utf8.count <= 2048,
              let parts = URLComponents(string: raw), parts.scheme == "https", parts.host == "auth.openai.com",
              parts.port == nil, parts.user == nil, parts.password == nil, parts.query == nil,
              parts.fragment == nil, parts.percentEncodedPath.hasPrefix("/"),
              !parts.percentEncodedPath.contains("%"), !parts.path.split(separator: "/").contains("..") else { return nil }
        return parts.url
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        do {
                try NativeSubscriptionStrictJSON.validate(data, maximumBytes: maximumBytes)
                guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NativeChatGPTSessionError.invalidResponse }
                return value
        } catch { throw NativeChatGPTSessionError.invalidResponse }
    }
}
