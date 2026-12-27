import Foundation
import FusionCore
import Network
import XCTest
@testable import FusionMac

final class NativeHTTPClientTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testExchangeCancelAndRevokeRetainOnlyHTTPStatus() async throws {
        let issuer = try NativeIssuer("https://fusion.example"), id = UUID()
        let attempt = try NativePKCE.makeAttempt(issuer: issuer)
        let start = try NativeAuthStart(issuer: issuer, transactionId: id,
            authorizationURL: issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString), expiresAt: now.addingTimeInterval(300))
        let transport = StubNativeHTTPTransport { request in
            NativeHTTPResult(statusCode: 503, url: request.url!, mimeType: "application/json", data: Data("SECRET token code callback email body".utf8))
        }
        let client = URLSessionNativeAuthClient(transport: transport, now: { self.now })
        do { _ = try await client.exchange(start: start, code: String(repeating: "c", count: 43), attempt: attempt); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .http(503)); XCTAssertFalse(error.localizedDescription.contains("SECRET")) }
        do { try await client.cancel(start: start, attempt: attempt); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .http(503)) }
        do { try await client.revoke(issuer: issuer, accessToken: NativeAccessToken("fna1_" + String(repeating: "a", count: 43))); XCTFail("Expected failure") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .http(503)) }
    }

    func testPlainCancel429AndRevokeRefusalRetainOnlyHTTPStatus() async throws {
        let issuer = try NativeIssuer("https://fusion.example"), id = UUID()
        let attempt = try NativePKCE.makeAttempt(issuer: issuer)
        let start = try NativeAuthStart(issuer: issuer, transactionId: id,
            authorizationURL: issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString), expiresAt: now.addingTimeInterval(300))
        let transport = StubNativeHTTPTransport { request in
            NativeHTTPResult(statusCode: request.url?.path == "/api/native/v1/auth/cancel" ? 429 : 503,
                             url: request.url!, mimeType: nil, data: Data(), retryAfter: "60")
        }
        let client = URLSessionNativeAuthClient(transport: transport, now: { self.now })
        do { try await client.cancel(start: start, attempt: attempt); XCTFail("Expected cancellation refusal") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .http(429)) }
        do { try await client.revoke(issuer: issuer, accessToken: NativeAccessToken("fna1_" + String(repeating: "a", count: 43))); XCTFail("Expected revocation refusal") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .http(503)) }
    }


    func testRefreshCapableServerAndOptInExchangeAreAccepted() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let descriptor: [String: Any] = ["protocolVersion": 1, "issuer": issuer.rawValue, "supportedProtocolVersions": [1],
            "authentication": ["method": "browser-pkce-broker", "refreshSupported": true], "capabilities": NativeCapability.allCases.map(\.rawValue)]
        let data = try JSONSerialization.data(withJSONObject: descriptor)
        let transport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: data) }
        _ = try await URLSessionNativeAuthClient(transport: transport).capabilities(issuer: issuer)
        let captured = await transport.lastRequest
        XCTAssertEqual(captured?.value(forHTTPHeaderField: "X-Fusion-Native-Refresh"), "1")
        XCTAssertEqual(captured?.value(forHTTPHeaderField: "X-Fusion-Native-Refresh-Window"), "workos")
    }

    func testExchangeAcceptsShortLivedRefreshCredentialWithoutWritingMetadata() async throws {
        let issuer = try NativeIssuer("https://fusion.example"), id = UUID()
        let attempt = try NativePKCE.makeAttempt(issuer: issuer)
        let start = try NativeAuthStart(issuer: issuer, transactionId: id,
            authorizationURL: issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString), expiresAt: now.addingTimeInterval(300))
        var object = sessionObject(issuer: issuer)
        object["tokenType"] = "Bearer"; object["accessToken"] = "fna1_" + String(repeating: "a", count: 43)
        object["refreshToken"] = "fnr1_" + String(repeating: "r", count: 43)
        object["refreshExpiresAt"] = "2033-05-18T04:03:20.000Z"
        let data = try JSONSerialization.data(withJSONObject: object)
        let transport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: data) }
        let grant = try await URLSessionNativeAuthClient(transport: transport, now: { self.now })
            .exchange(start: start, code: String(repeating: "c", count: 43), attempt: attempt)
        let metadata = try JSONEncoder().encode(NativeStoredAccount(session: grant.session))
        XCTAssertFalse(String(decoding: metadata, as: UTF8.self).contains("fnr1_"))
    }

    func testRefreshUsesOnlyTheBoundRefreshCredentialAndRejectsAnotherSession() async throws {
        let issuer = try NativeIssuer("https://fusion.example"), id = UUID()
        let session = try NativeSession(issuer: issuer, sessionId: id,
            account: NativeAccount(ownerId: "alice", displayName: "Alice", email: "alice@example.com"),
            expiresAt: now.addingTimeInterval(120), capabilities: NativeCapability.allCases)
        let credential = try NativeRefreshCredential("fnr1_" + String(repeating: "r", count: 43), expiresAt: now.addingTimeInterval(1800))
        var object = sessionObject(issuer: issuer); object["sessionId"] = id.uuidString
        object["tokenType"] = "Bearer"; object["accessToken"] = "fna1_" + String(repeating: "b", count: 43)
        object["refreshToken"] = "fnr1_" + String(repeating: "s", count: 43); object["refreshExpiresAt"] = "2033-05-18T04:03:20.000Z"
        let data = try JSONSerialization.data(withJSONObject: object)
        let transport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: data) }
        let grant = try await URLSessionNativeAuthClient(transport: transport, now: { self.now }).refresh(session: session, credential: credential)
        XCTAssertEqual(grant.session.credentialKey, session.credentialKey)
        XCTAssertNotEqual(grant.refreshCredential, credential)
        let captured = await transport.lastRequest; let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.url?.path, "/api/native/v1/auth/refresh")
        XCTAssertEqual(request.httpMethod, "POST"); XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["protocolVersion", "sessionId", "refreshToken"])
        XCTAssertEqual(body["refreshToken"] as? String, credential.rawValue)
        object["sessionId"] = UUID().uuidString
        let foreign = try JSONSerialization.data(withJSONObject: object)
        let wrong = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: foreign) }
        do { _ = try await URLSessionNativeAuthClient(transport: wrong, now: { self.now }).refresh(session: session, credential: credential); XCTFail("Foreign session accepted") }
        catch { XCTAssertTrue(error is NativeSessionIdentityMismatch) }

        object.removeValue(forKey: "refreshToken")
        object.removeValue(forKey: "refreshExpiresAt")
        let incomplete = try JSONSerialization.data(withJSONObject: object)
        let partial = StubNativeHTTPTransport { request in
            NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: incomplete)
        }
        do { _ = try await URLSessionNativeAuthClient(transport: partial, now: { self.now }).refresh(session: session, credential: credential); XCTFail("Incomplete grant accepted") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .invalidResponse) }
    }

    func testRefreshDenialUsesOnlyMachineCodeAndNeverServerErrorText() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
        for (status, code, expected) in [(401, "session_revoked", NativeIdentityError.signedOut), (403, "access_denied", .signedOut), (400, "invalid_grant", .serverRejected), (503, "backend_unavailable", .serverRejected)] {
            let data = try JSONSerialization.data(withJSONObject: ["protocolVersion": 1, "error": ["code": code, "message": "SECRET untrusted diagnostic", "retryable": false]])
            let transport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: status, url: request.url!, mimeType: "application/json", data: data) }
            do { _ = try await URLSessionNativeAuthClient(transport: transport).session(issuer: issuer, accessToken: token); XCTFail("Denial accepted") }
            catch { XCTAssertEqual(error as? NativeIdentityError, expected); XCTAssertFalse(error.localizedDescription.contains("SECRET")) }
        }
    }

    func testRefreshRefusalRequiresAnUnambiguousNonRetryableEnvelope() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "alice", displayName: "Alice", email: "alice@example.com"),
            expiresAt: now.addingTimeInterval(120), capabilities: NativeCapability.allCases)
        let credential = try NativeRefreshCredential("fnr1_" + String(repeating: "r", count: 43),
                                                     expiresAt: now.addingTimeInterval(1800))
        let cases: [(Int, String, Any, Any, NativeIdentityError)] = [
            (400, "invalid_grant", "Already used", true, .serverRejected),
            (401, "invalid_grant", "Already used", false, .serverRejected),
            (400, "invalid_grant", 0, false, .serverRejected),
            (401, "session_revoked", "Ended", true, .serverRejected),
            (401, "session_revoked", "Ended", 0, .serverRejected),
            (401, "session_revoked", 0, false, .serverRejected),
            (400, "session_revoked", "Ended", false, .serverRejected),
            (401, "session_revoked", "Ended", false, .signedOut),
            (401, "session_expired", "Ended", false, .signedOut),
            (403, "access_denied", "Denied", false, .signedOut),
        ]
        for (status, code, message, retryable, expected) in cases {
            let data = try JSONSerialization.data(withJSONObject: [
                "protocolVersion": 1, "error": ["code": code, "message": message, "retryable": retryable]
            ])
            let transport = StubNativeHTTPTransport { request in
                NativeHTTPResult(statusCode: status, url: request.url!, mimeType: "application/json", data: data)
            }
            let client = URLSessionNativeAuthClient(transport: transport, now: { self.now })
            do {
                _ = try await client.refresh(session: session, credential: credential)
                XCTFail("Expected refresh failure")
            } catch {
                XCTAssertEqual(error as? NativeIdentityError, expected, "\(status) \(code)")
            }
        }
    }

    func testRefreshWindowCanLastUntilWorkOSSessionExpiry() async throws {
        let issuer = try NativeIssuer("https://fusion.example"), id = UUID()
        let attempt = try NativePKCE.makeAttempt(issuer: issuer)
        let start = try NativeAuthStart(issuer: issuer, transactionId: id,
            authorizationURL: issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString), expiresAt: now.addingTimeInterval(300))
        var object = sessionObject(issuer: issuer)
        object["tokenType"] = "Bearer"; object["accessToken"] = "fna1_" + String(repeating: "a", count: 43)
        object["refreshToken"] = "fnr1_" + String(repeating: "r", count: 43)
        object["refreshExpiresAt"] = "2033-05-19T03:33:20.000Z"
        let data = try JSONSerialization.data(withJSONObject: object)
        let transport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: data) }
        let grant = try await URLSessionNativeAuthClient(transport: transport, now: { self.now }).exchange(start: start, code: String(repeating: "c", count: 43), attempt: attempt)
        XCTAssertEqual(grant.refreshCredential?.expiresAt, now.addingTimeInterval(86_400))
        XCTAssertEqual(grant.session.expiresAt, now.addingTimeInterval(120), "Access remains short-lived.")
    }

    func testCapabilitiesRedirectAndHTMLExplainServerUpgrade() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        for (status, mime) in [(307, "text/html"), (200, "text/html"), (404, "text/html"), (200, "application/xhtml+xml")] {
            let transport = StubNativeHTTPTransport { request in
                NativeHTTPResult(statusCode: status, url: request.url!, mimeType: mime, data: Data("<html>Sign in</html>".utf8))
            }
            do {
                _ = try await URLSessionNativeAuthClient(transport: transport).capabilities(issuer: issuer)
                XCTFail("Legacy browser response accepted")
            } catch {
                XCTAssertEqual(error.localizedDescription, "This server doesn't support Fusion sign-in yet. Update the server, then try again.")
            }
        }
        let transport = StubNativeHTTPTransport { _ in throw NativeIdentityError.redirectRejected }
        do {
            _ = try await URLSessionNativeAuthClient(transport: transport).capabilities(issuer: issuer)
            XCTFail("Transport redirect accepted")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This server doesn't support Fusion sign-in yet. Update the server, then try again.")
        }
    }

    func testCapabilitiesKeepURLSizeAndTransportFailuresDistinct() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        for (url, data, expected) in [
            (URL(string: "https://other.example/api/native/v1/capabilities")!, Data(), NativeIdentityError.redirectRejected),
            (issuer.endpoint("/api/native/v1/capabilities"), Data(repeating: 65, count: 65_537), .responseTooLarge)
        ] {
            let transport = StubNativeHTTPTransport { _ in NativeHTTPResult(statusCode: 200, url: url, mimeType: "text/html", data: data) }
            do { _ = try await URLSessionNativeAuthClient(transport: transport).capabilities(issuer: issuer); XCTFail("Unsafe capabilities accepted") }
            catch { XCTAssertEqual(error as? NativeIdentityError, expected) }
        }
        let transport = StubNativeHTTPTransport { _ in throw NativeIdentityError.transportUnavailable }
        do { _ = try await URLSessionNativeAuthClient(transport: transport).capabilities(issuer: issuer); XCTFail("Transport failure ignored") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .transportUnavailable) }
    }

    func testStartAndExchangeValidateWireAndOnlySendExplicitCredential() async throws {
        let issuer = try NativeIssuer("https://fusion.example"), transaction = UUID()
        let attempt = try NativePKCE.makeAttempt(issuer: issuer)
        let startBody: [String: Any] = ["protocolVersion": 1, "issuer": issuer.rawValue, "transactionId": transaction.uuidString,
            "authorizationUrl": issuer.rawValue + "/native/auth/authorize?transactionId=" + transaction.uuidString,
            "expiresAt": "2033-05-18T03:35:20.000Z"]
        let data = try JSONSerialization.data(withJSONObject: startBody)
        let transport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: data) }
        let client = URLSessionNativeAuthClient(transport: transport, now: { self.now })
        let start = try await client.start(attempt)
        XCTAssertEqual(start.transactionId, transaction)
        let capturedRequest = await transport.lastRequest
        let request = try XCTUnwrap(capturedRequest)
        // The server can spend 15s checking upstream identity plus 2s in its
        // bounded database wait; the client must not expire before that budget.
        XCTAssertEqual(request.timeoutInterval, 25)
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        XCTAssertEqual(body["codeChallenge"] as? String, attempt.codeChallenge)
        XCTAssertNil(body["codeVerifier"])

        let token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
        var grantObject = sessionObject(issuer: issuer)
        grantObject["tokenType"] = "Bearer"; grantObject["accessToken"] = token.rawValue
        let grantData = try JSONSerialization.data(withJSONObject: grantObject)
        let exchangeTransport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: grantData) }
        let grant = try await URLSessionNativeAuthClient(transport: exchangeTransport, now: { self.now })
            .exchange(start: start, code: String(repeating: "c", count: 43), attempt: attempt)
        XCTAssertEqual(grant.accessToken, token)
        XCTAssertEqual(grant.session.account.ownerId, "alice")
        let capturedExchange = await exchangeTransport.lastRequest
        let exchangeRequest = try XCTUnwrap(capturedExchange)
        XCTAssertEqual(exchangeRequest.timeoutInterval, 25)
        let exchangeBody = try XCTUnwrap(JSONSerialization.jsonObject(with: exchangeRequest.httpBody!) as? [String: Any])
        XCTAssertEqual(exchangeBody["codeVerifier"] as? String, attempt.codeVerifier)
        XCTAssertEqual(exchangeBody["transactionId"] as? String, start.transactionId.uuidString.lowercased())
        XCTAssertNil(exchangeRequest.value(forHTTPHeaderField: "Authorization"))

        let sessionData = try JSONSerialization.data(withJSONObject: sessionObject(issuer: issuer))
        let sessionTransport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: sessionData) }
        let sessionClient = URLSessionNativeAuthClient(transport: sessionTransport, now: { self.now })
        _ = try await sessionClient.session(issuer: issuer, accessToken: token)
        let capturedSessionRequest = await sessionTransport.lastRequest
        let sessionRequest = try XCTUnwrap(capturedSessionRequest)
        XCTAssertEqual(sessionRequest.timeoutInterval, 25)
        XCTAssertEqual(sessionRequest.value(forHTTPHeaderField: "Authorization"), "Bearer " + token.rawValue)
    }

    func testOversizedRedirectMismatchedURLAndUnsafeErrorAreRejected() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
        for (status, target, bytes, expected) in [
            (200, issuer.endpoint("/api/native/v1/session"), Data(repeating: 65, count: 65_537), NativeIdentityError.responseTooLarge),
            (302, issuer.endpoint("/api/native/v1/session"), Data(), .redirectRejected),
            (200, URL(string: "https://other.example/api/native/v1/session")!, Data(), .redirectRejected),
            (500, issuer.endpoint("/api/native/v1/session"), Data("SECRET internal diagnostic".utf8), .serverRejected)
        ] {
            let transport = StubNativeHTTPTransport { _ in NativeHTTPResult(statusCode: status, url: target, mimeType: "application/json", data: bytes) }
            do { _ = try await URLSessionNativeAuthClient(transport: transport).session(issuer: issuer, accessToken: token); XCTFail("Expected rejection") }
            catch { XCTAssertEqual(error as? NativeIdentityError, expected); XCTAssertFalse(error.localizedDescription.contains("SECRET")) }
        }
    }

    func testWrongVersionIssuerExpiryAndCapabilitiesFailClosed() async throws {
        let issuer = try NativeIssuer("https://fusion.example"), token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
        for (key, value) in [("protocolVersion", 2 as Any), ("protocolVersion", true as Any), ("issuer", "https://evil.example" as Any),
                             ("expiresAt", "2033-05-18T03:00:00.000Z" as Any), ("expiresAt", "2034-05-18T03:35:20.000Z" as Any),
                             ("capabilities", ["identity.read", "capabilities.read", "tools.execute"] as Any)] {
            var body = sessionObject(issuer: issuer); body[key] = value
            let data = try JSONSerialization.data(withJSONObject: body)
            let transport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: data) }
            do { _ = try await URLSessionNativeAuthClient(transport: transport, now: { self.now }).session(issuer: issuer, accessToken: token); XCTFail("Accepted \(key)") } catch { }
        }
    }

    func testRealTransportStopsOversizedChunkStreamWithoutNetwork() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OversizedNativeURLProtocol.self]
        let transport = CookieFreeNativeHTTPTransport(configuration: configuration)
        do { _ = try await transport.send(URLRequest(url: URL(string: "https://fixture.invalid/large")!), maximumResponseBytes: 65_536); XCTFail("Unbounded body accepted") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .responseTooLarge) }
    }

    func testTransportBudgetAllowsBoundedServerChecksWithoutRemovingOverallDeadline() {
        let input = URLSessionConfiguration.ephemeral
        input.timeoutIntervalForRequest = 1
        input.timeoutIntervalForResource = 120
        let configuration = CookieFreeNativeHTTPTransport.makeConfiguration(from: input)
        XCTAssertEqual(configuration.timeoutIntervalForRequest, 25)
        XCTAssertGreaterThan(configuration.timeoutIntervalForRequest, 15 + 2)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 30)
        XCTAssertFalse(configuration.waitsForConnectivity)
        // Configuration is copied: test injection cannot mutate a live session.
        XCTAssertEqual(input.timeoutIntervalForRequest, 1)
        XCTAssertEqual(input.timeoutIntervalForResource, 120)

        // Capacity verification has a separate finite budget for its two
        // near-window marker requests; that must not widen ordinary auth.
        let probeConfiguration = CookieFreeNativeHTTPTransport.makeConfiguration(
            from: input,
            requestTimeout: 120,
            resourceTimeout: 125
        )
        XCTAssertEqual(probeConfiguration.timeoutIntervalForRequest, 120)
        XCTAssertEqual(probeConfiguration.timeoutIntervalForResource, 125)
    }

    func testCapabilitiesAreReadOnlyAndCancelRevokeRequireEmpty204() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let descriptor: [String: Any] = ["protocolVersion": 1, "issuer": issuer.rawValue, "supportedProtocolVersions": [1],
            "authentication": ["method": "browser-pkce-broker", "refreshSupported": false], "capabilities": NativeCapability.allCases.map(\.rawValue)]
        let bytes = try JSONSerialization.data(withJSONObject: descriptor)
        let capabilitiesTransport = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: bytes) }
        let result = try await URLSessionNativeAuthClient(transport: capabilitiesTransport).capabilities(issuer: issuer)
        XCTAssertEqual(Set(result.capabilities), Set(NativeCapability.allCases))
        let noContent = StubNativeHTTPTransport { request in NativeHTTPResult(statusCode: 204, url: request.url!, mimeType: nil, data: Data()) }
        let client = URLSessionNativeAuthClient(transport: noContent), attempt = try NativePKCE.makeAttempt(issuer: issuer), transaction = UUID()
        let start = try NativeAuthStart(issuer: issuer, transactionId: transaction,
            authorizationURL: URL(string: issuer.rawValue + "/native/auth/authorize?transactionId=" + transaction.uuidString)!, expiresAt: now)
        try await client.cancel(start: start, attempt: attempt)
        let capturedCancel = await noContent.lastRequest
        XCTAssertEqual(capturedCancel?.url?.path, "/api/native/v1/auth/cancel")
        XCTAssertNil(capturedCancel?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(capturedCancel?.timeoutInterval, 25)
        try await client.revoke(issuer: issuer, accessToken: NativeAccessToken("fna1_" + String(repeating: "a", count: 43)))
        let capturedRevoke = await noContent.lastRequest
        XCTAssertEqual(capturedRevoke?.httpMethod, "DELETE")
        XCTAssertNotNil(capturedRevoke?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(capturedRevoke?.timeoutInterval, 25)
    }

    func testRealTransportRejectsRedirectWithoutContactingLocation() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectNativeURLProtocol.self]
        let transport = CookieFreeNativeHTTPTransport(configuration: configuration)
        do { _ = try await transport.send(URLRequest(url: URL(string: "https://fixture.invalid/redirect")!), maximumResponseBytes: 65_536); XCTFail("Redirect accepted") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .redirectRejected) }
    }

    func testRealTransportPreservesAuthRedirectNumbersWithoutChangingOtherNativeErrors() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectNativeURLProtocol.self]
        let client = URLSessionNativeAuthClient(transport: CookieFreeNativeHTTPTransport(configuration: configuration, reportsHTTPStatus: true), now: { self.now })
        let issuer = try NativeIssuer("https://fixture.invalid"), id = UUID()
        let attempt = try NativePKCE.makeAttempt(issuer: issuer)
        let start = try NativeAuthStart(issuer: issuer, transactionId: id,
            authorizationURL: issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString), expiresAt: now.addingTimeInterval(300))
        let token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
        do { _ = try await client.exchange(start: start, code: String(repeating: "c", count: 43), attempt: attempt); XCTFail("Redirect accepted") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .http(302)) }
        do { try await client.cancel(start: start, attempt: attempt); XCTFail("Redirect accepted") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .http(302)) }
        do { try await client.revoke(issuer: issuer, accessToken: token); XCTFail("Redirect accepted") }
        catch { XCTAssertEqual(error as? NativeAuthStatus, .http(302)) }
        do { _ = try await client.session(issuer: issuer, accessToken: token); XCTFail("Redirect accepted") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .redirectRejected) }
        do { _ = try await client.capabilities(issuer: issuer); XCTFail("Redirect accepted") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .nativeSignInUnsupported) }
    }

    func testRealTransportPreservesStatusAtHeaderAndStreamingResponseCaps() async throws {
        let protocols: [(URLProtocol.Type, Int)] = [(OversizedHeaderNativeURLProtocol.self, 503), (OversizedNativeURLProtocol.self, 200)]
        for (protocolType, status) in protocols {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [protocolType]
            let client = URLSessionNativeAuthClient(transport: CookieFreeNativeHTTPTransport(configuration: configuration, reportsHTTPStatus: true), now: { self.now })
            let issuer = try NativeIssuer("https://fixture.invalid"), id = UUID()
            let attempt = try NativePKCE.makeAttempt(issuer: issuer)
            let start = try NativeAuthStart(issuer: issuer, transactionId: id,
                authorizationURL: issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString), expiresAt: now.addingTimeInterval(300))
            let token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
            do { _ = try await client.exchange(start: start, code: String(repeating: "c", count: 43), attempt: attempt); XCTFail("Oversize response accepted") }
            catch { XCTAssertEqual(error as? NativeAuthStatus, .http(status)) }
            do { try await client.cancel(start: start, attempt: attempt); XCTFail("Oversize response accepted") }
            catch { XCTAssertEqual(error as? NativeAuthStatus, .http(status)) }
            do { try await client.revoke(issuer: issuer, accessToken: token); XCTFail("Oversize response accepted") }
            catch { XCTAssertEqual(error as? NativeAuthStatus, .http(status)) }
            do { _ = try await client.session(issuer: issuer, accessToken: token); XCTFail("Oversize response accepted") }
            catch { XCTAssertEqual(error as? NativeIdentityError, .responseTooLarge) }
            do { _ = try await client.capabilities(issuer: issuer); XCTFail("Oversize response accepted") }
            catch { XCTAssertEqual(error as? NativeIdentityError, .responseTooLarge) }
        }
    }

    func testOptionalScopesAreRequestedSeparatelyAndNeverPersistedAsMetadataAuthority() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let id = UUID()
        let expectedStart = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1, "issuer": issuer.rawValue, "transactionId": id.uuidString,
            "authorizationUrl": issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString).absoluteString,
            "expiresAt": "2033-05-18T03:35:20.000Z"
        ])
        let startTransport = StubNativeHTTPTransport { request in
            NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: expectedStart)
        }
        let startClient = URLSessionNativeAuthClient(transport: startTransport, now: { self.now })
        for scope: NativeHostedConsentScope? in [nil, .vaultSync, .share] {
            let attempt = try NativePKCE.makeAttempt(issuer: issuer, consentScope: scope)
            _ = try await startClient.start(attempt)
            let captured = await startTransport.lastRequest
            let body = try XCTUnwrap(captured?.httpBody)
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(parsed["scope"] as? String, scope?.rawValue)
        }

        var object = sessionObject(issuer: issuer)
        object["capabilities"] = NativeCapability.allCases.map(\.rawValue) + [NativeSession.vaultSyncCapability]
        let verifiedBytes = try JSONSerialization.data(withJSONObject: object)
        let lookup = StubNativeHTTPTransport { request in
            NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: verifiedBytes)
        }
        let session = try await URLSessionNativeAuthClient(transport: lookup, now: { self.now })
            .session(issuer: issuer, accessToken: NativeAccessToken("fna1_" + String(repeating: "f", count: 43)))
        XCTAssertTrue(session.hasVaultSyncConsent)
        let stored = NativeStoredAccount(session: session)
        XCTAssertFalse(stored.session.hasVaultSyncConsent)
        let encoded = try JSONEncoder().encode(stored)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(NativeSession.vaultSyncCapability))
        XCTAssertEqual(try JSONDecoder().decode(NativeStoredAccount.self, from: encoded), stored)
    }

    func testReplyWithBothOptionalScopesIsRefused() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        var object = sessionObject(issuer: issuer)
        object["capabilities"] = NativeCapability.allCases.map(\.rawValue) + [NativeSession.vaultSyncCapability, NativeSession.shareCapability]
        let data = try JSONSerialization.data(withJSONObject: object)
        let client = URLSessionNativeAuthClient(transport: StubNativeHTTPTransport { request in
            NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: data)
        }, now: { self.now })
        do {
            _ = try await client.session(issuer: issuer, accessToken: NativeAccessToken("fna1_" + String(repeating: "x", count: 43)))
            XCTFail("A native session admitted both scopes")
        } catch { XCTAssertEqual(error as? NativeIdentityError, .invalidProtocol) }
    }

    func testCapabilitiesAndSessionAcceptUnknownExtrasAndRejectInvalidLists() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
        let core = ["identity.read", "capabilities.read", "session.revoke"]
        let liveFive = core + ["chat-run-v1", "models-v1"]
        let corePlusFiveUnknown = core + ["future-a", "future-b", "future-c", "future-d", "future-e"]

        for list in [liveFive, core, corePlusFiveUnknown] {
            let capBody: [String: Any] = [
                "protocolVersion": 1, "issuer": issuer.rawValue, "supportedProtocolVersions": [1],
                "authentication": ["method": "browser-pkce-broker", "refreshSupported": true],
                "capabilities": list,
            ]
            let capData = try JSONSerialization.data(withJSONObject: capBody)
            let capClient = URLSessionNativeAuthClient(transport: StubNativeHTTPTransport { request in
                NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: capData)
            }, now: { self.now })
            let descriptor = try await capClient.capabilities(issuer: issuer)
            XCTAssertEqual(Set(descriptor.capabilities), Set(NativeCapability.allCases))

            var sesBody = sessionObject(issuer: issuer)
            sesBody["capabilities"] = list
            let sesData = try JSONSerialization.data(withJSONObject: sesBody)
            let sesClient = URLSessionNativeAuthClient(transport: StubNativeHTTPTransport { request in
                NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: sesData)
            }, now: { self.now })
            let session = try await sesClient.session(issuer: issuer, accessToken: token)
            XCTAssertEqual(Set(session.capabilities), Set(NativeCapability.allCases))
        }

        let invalidCapabilities: [[Any]] = [
            ["identity.read", "capabilities.read"],
            core + ["identity.read"],
            core + ["future-a", "future-a"],
            core + [42],
            core + [true],
            core + [NSNull()],
        ]
        for bad in invalidCapabilities {
            let capBody: [String: Any] = [
                "protocolVersion": 1, "issuer": issuer.rawValue, "supportedProtocolVersions": [1],
                "authentication": ["method": "browser-pkce-broker", "refreshSupported": true],
                "capabilities": bad,
            ]
            let capData = try JSONSerialization.data(withJSONObject: capBody)
            let capClient = URLSessionNativeAuthClient(transport: StubNativeHTTPTransport { request in
                NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: capData)
            }, now: { self.now })
            do { _ = try await capClient.capabilities(issuer: issuer); XCTFail("Accepted invalid capabilities") }
            catch { XCTAssertEqual(error as? NativeIdentityError, .invalidProtocol) }

            var sesBody = sessionObject(issuer: issuer)
            sesBody["capabilities"] = bad
            let sesData = try JSONSerialization.data(withJSONObject: sesBody)
            let sesClient = URLSessionNativeAuthClient(transport: StubNativeHTTPTransport { request in
                NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: sesData)
            }, now: { self.now })
            do { _ = try await sesClient.session(issuer: issuer, accessToken: token); XCTFail("Accepted invalid session capabilities") }
            catch { XCTAssertEqual(error as? NativeIdentityError, .invalidProtocol) }
        }

        let wrongIssuerCap: [String: Any] = [
            "protocolVersion": 1, "issuer": "https://other.example", "supportedProtocolVersions": [1],
            "authentication": ["method": "browser-pkce-broker", "refreshSupported": true],
            "capabilities": liveFive,
        ]
        let wrongIssuerData = try JSONSerialization.data(withJSONObject: wrongIssuerCap)
        let wrongIssuerClient = URLSessionNativeAuthClient(transport: StubNativeHTTPTransport { request in
            NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: wrongIssuerData)
        }, now: { self.now })
        do { _ = try await wrongIssuerClient.capabilities(issuer: issuer); XCTFail("Accepted wrong issuer") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .invalidProtocol) }

        var wrongIssuerSes = sessionObject(issuer: issuer)
        wrongIssuerSes["issuer"] = "https://other.example"
        wrongIssuerSes["capabilities"] = liveFive
        let wrongIssuerSesData = try JSONSerialization.data(withJSONObject: wrongIssuerSes)
        let wrongIssuerSesClient = URLSessionNativeAuthClient(transport: StubNativeHTTPTransport { request in
            NativeHTTPResult(statusCode: 200, url: request.url!, mimeType: "application/json", data: wrongIssuerSesData)
        }, now: { self.now })
        do { _ = try await wrongIssuerSesClient.session(issuer: issuer, accessToken: token); XCTFail("Accepted wrong session issuer") }
        catch { XCTAssertTrue(error is NativeSessionIdentityMismatch) }

        // Direct NativeSession Codable decode ignores unknown strings and rejects duplicates/missing core/non-strings.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let rawSession: [String: Any] = [
            "issuer": issuer.rawValue, "sessionId": UUID().uuidString,
            "account": ["ownerId": "alice", "displayName": "Alice", "email": "alice@example.com"],
            "expiresAt": now.addingTimeInterval(300).timeIntervalSince1970 * 1000,
            "capabilities": liveFive,
        ]
        let decoded = try decoder.decode(NativeSession.self, from: JSONSerialization.data(withJSONObject: rawSession))
        XCTAssertEqual(Set(decoded.capabilities), Set(NativeCapability.allCases))
        for bad in invalidCapabilities {
            var badSession = rawSession
            badSession["capabilities"] = bad
            XCTAssertThrowsError(try decoder.decode(NativeSession.self, from: JSONSerialization.data(withJSONObject: badSession)))
        }
    }

    func testAuthRateLimitUsesServerMessageOrFallbackOverLoopback() async throws {
        let tooMany = "Too many devices are signed in to this account. Sign out of one you don't use, then try again."
        let jsonBody = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1,
            "error": ["code": "too_many_sessions", "message": tooMany, "retryable": false],
        ])
        let blankBody = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1,
            "error": ["code": "rate_limited", "message": "   \n  ", "retryable": true],
        ])
        let controlBody = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1,
            "error": ["code": "rate_limited", "message": "bad\u{0000}message", "retryable": true],
        ])
        let cases: [(name: String, contentType: String?, body: Data, expected: String?)] = [
            ("with-message", "application/json", jsonBody, tooMany),
            ("empty-body", nil, Data(), nil),
            ("empty-json", "application/json", Data(), nil),
            ("blank-message", "application/json", blankBody, nil),
            ("control-char", "application/json", controlBody, nil),
            ("plain-text", "text/plain", Data("Too Many Requests".utf8), nil),
        ]

        for item in cases {
            let server = try await NativeAuthLoopbackServer { _ in
                (429, item.contentType, item.body)
            }
            defer { server.stop() }
            let issuer = try NativeIssuer("http://127.0.0.1:\(server.port)")
            let client = URLSessionNativeAuthClient(
                transport: CookieFreeNativeHTTPTransport(reportsHTTPStatus: true),
                now: { self.now }
            )
            let id = UUID()
            let attempt = try NativePKCE.makeAttempt(issuer: issuer)
            let start = try NativeAuthStart(
                issuer: issuer,
                transactionId: id,
                authorizationURL: issuer.endpoint("/native/auth/authorize?transactionId=" + id.uuidString),
                expiresAt: now.addingTimeInterval(300)
            )
            let session = try NativeSession(
                issuer: issuer,
                sessionId: id,
                account: NativeAccount(ownerId: "alice", displayName: "Alice", email: "alice@example.com"),
                expiresAt: now.addingTimeInterval(120),
                capabilities: NativeCapability.allCases
            )
            let refresh = try NativeRefreshCredential("fnr1_" + String(repeating: "r", count: 43), expiresAt: now.addingTimeInterval(1800))
            let expectedError = NativeAuthRateLimitError(serverMessage: item.expected)
            let expectedText = item.expected ?? "Your Fusion server is busy. Try again in a minute."

            do { _ = try await client.start(attempt); XCTFail("Expected 429 on start (\(item.name))") }
            catch {
                XCTAssertEqual(error as? NativeAuthRateLimitError, expectedError, "start \(item.name)")
                XCTAssertEqual(error.localizedDescription, expectedText, "start \(item.name)")
            }
            do { _ = try await client.exchange(start: start, code: String(repeating: "c", count: 43), attempt: attempt); XCTFail("Expected 429 on exchange (\(item.name))") }
            catch {
                XCTAssertEqual(error as? NativeAuthRateLimitError, expectedError, "exchange \(item.name)")
                XCTAssertEqual(error.localizedDescription, expectedText, "exchange \(item.name)")
            }
            do { _ = try await client.refresh(session: session, credential: refresh); XCTFail("Expected 429 on refresh (\(item.name))") }
            catch {
                XCTAssertEqual(error as? NativeAuthRateLimitError, expectedError, "refresh \(item.name)")
                XCTAssertEqual(error.localizedDescription, expectedText, "refresh \(item.name)")
            }
            // Non-auth-grant endpoints retain closed numeric status reporting.
            do { try await client.cancel(start: start, attempt: attempt); XCTFail("Expected 429 on cancel (\(item.name))") }
            catch { XCTAssertEqual(error as? NativeAuthStatus, .http(429), "cancel \(item.name)") }
            let token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
            do { try await client.revoke(issuer: issuer, accessToken: token); XCTFail("Expected 429 on revoke (\(item.name))") }
            catch { XCTAssertEqual(error as? NativeAuthStatus, .http(429), "revoke \(item.name)") }
        }
    }

    private func sessionObject(issuer: NativeIssuer) -> [String: Any] {
        ["protocolVersion": 1, "issuer": issuer.rawValue, "sessionId": UUID().uuidString,
         "account": ["ownerId": "alice", "displayName": "Alice", "email": "alice@example.com", "organizationId": NSNull()],
         "expiresAt": "2033-05-18T03:35:20.000Z", "capabilities": NativeCapability.allCases.map(\.rawValue)]
    }
}

private actor StubNativeHTTPTransport: NativeHTTPTransport {
    var lastRequest: URLRequest?
    let respond: @Sendable (URLRequest) throws -> NativeHTTPResult
    init(respond: @escaping @Sendable (URLRequest) throws -> NativeHTTPResult) { self.respond = respond }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> NativeHTTPResult { lastRequest = request; return try respond(request) }
}

private final class OversizedNativeURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for _ in 0..<17 { client?.urlProtocol(self, didLoad: Data(repeating: 65, count: 4096)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

private final class RedirectNativeURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": "https://never-contact.invalid/secret"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

private final class OversizedHeaderNativeURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json", "Content-Length": "70000"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

final class NativeAuthLoopbackServer: @unchecked Sendable {
    typealias Handler = @Sendable (String) -> (status: Int, contentType: String?, body: Data)
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fusion.tests.native-auth-loopback")
    let port: UInt16

    init(handler: @escaping Handler) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let queue = self.queue
        listener.newConnectionHandler = { connection in
            Self.handle(connection, queue: queue, buffer: Data(), handler: handler)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            listener.stateUpdateHandler = { state in
                lock.lock()
                defer { lock.unlock() }
                guard !resumed else { return }
                switch state {
                case .ready:
                    if let assigned = listener.port?.rawValue {
                        resumed = true
                        continuation.resume(returning: assigned)
                    }
                case .failed(let error):
                    resumed = true
                    continuation.resume(throwing: error)
                case .cancelled:
                    resumed = true
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        self.port = port
    }

    func stop() { listener.cancel() }
    deinit { listener.cancel() }

    private static func handle(_ connection: NWConnection, queue: DispatchQueue, buffer: Data, handler: @escaping Handler) {
        if buffer.isEmpty { connection.start(queue: queue) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, _ in
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if let range = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(decoding: accumulated[..<range.lowerBound], as: UTF8.self)
                let firstLine = headerText.split(separator: "\r\n", maxSplits: 1).first ?? ""
                let parts = firstLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : "/"
                let response = handler(path)
                let reason = switch response.status {
                case 200: "OK"
                case 204: "No Content"
                case 429: "Too Many Requests"
                default: "Error"
                }
                var head = "HTTP/1.1 \(response.status) \(reason)\r\n"
                if let contentType = response.contentType {
                    head += "Content-Type: \(contentType)\r\n"
                }
                head += "Content-Length: \(response.body.count)\r\nConnection: close\r\n\r\n"
                var wire = Data(head.utf8)
                wire.append(response.body)
                connection.send(content: wire, completion: .contentProcessed { _ in connection.cancel() })
            } else if isComplete || accumulated.count >= 65_536 {
                connection.cancel()
            } else {
                handle(connection, queue: queue, buffer: accumulated, handler: handler)
            }
        }
    }
}
