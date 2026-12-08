import Foundation
import XCTest
@testable import FusionMac

final class NativeChatGPTSessionTests: XCTestCase {
    func testExchangeUsesIssuedClientPKCEAndVerifiedAccountWithoutLeakingDiagnostics() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let credentials = try await fixture.client.exchange(fixture.code())
        XCTAssertEqual(credentials.identity.subject, "account-A")
        XCTAssertEqual(credentials.identity.clientID, "oaiapp_fixture")
        XCTAssertEqual(credentials.expiresAt, fixture.clock.now().addingTimeInterval(60))
        XCTAssertFalse(String(describing: credentials).contains("synthetic-access"))
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.count, 3)
        let exchange = try XCTUnwrap(requests.last)
        XCTAssertEqual(exchange.url, NativeChatGPTProtocolClient.tokenURL)
        XCTAssertEqual(exchange.httpMethod, "POST")
        XCTAssertFalse(exchange.httpShouldHandleCookies)
        XCTAssertNil(exchange.value(forHTTPHeaderField: "Authorization"))
        let form = try XCTUnwrap(String(data: try XCTUnwrap(exchange.httpBody), encoding: .utf8))
        XCTAssertTrue(form.contains("client_id=oaiapp_fixture"))
        XCTAssertTrue(form.contains("code_verifier=" + fixture.verifier))
        XCTAssertTrue(form.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A54321%2Fauth%2Fcallback"))
        XCTAssertTrue(form.contains("code=fixture%2Bcode%26value"))
        XCTAssertFalse(form.contains("client_secret"))
    }

    func testDiscoveryCannotRedirectCredentialsOrKeysOutsideTheIssuer() async throws {
        for change in [
            ["issuer": "https://attacker.invalid"],
            ["token_endpoint": "https://attacker.invalid/token"],
            ["jwks_uri": "https://auth.openai.com@attacker.invalid/keys"],
            ["jwks_uri": "http://auth.openai.com/keys"],
            ["revocation_endpoint": "https://auth.openai.com/revoke?token=x"],
            ["revocation_endpoint": "https://auth.openai.com/%2e%2e/revoke"]
        ] {
            let fixture = try NativeChatGPTSessionFixture()
            await fixture.transport.replaceDiscovery(change)
            do { _ = try await fixture.client.exchange(fixture.code()); XCTFail("Unsafe metadata admitted") }
            catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .invalidResponse) }
            let requests = await fixture.transport.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testInvalidTokenScopeTypeExpiryAndIdentityNeverPublish() async throws {
        for change: [String: Any] in [
            ["scope": "openid profile"], ["scope": NativeChatGPTAuthorizationAttempt.scopes + " openid"],
            ["token_type": "MAC"], ["expires_in": true], ["expires_in": 0], ["expires_in": 1.5],
            ["access_token": "bad\r\nAuthorization: injected"], ["refresh_token": ""], ["id_token": "forged"]
        ] {
            let fixture = try NativeChatGPTSessionFixture()
            await fixture.transport.changeTokenResponse(change)
            do { _ = try await fixture.signIn(); XCTFail("Invalid token response admitted") } catch {}
            let state = await fixture.session.state
            XCTAssertEqual(state, .cleanupIncomplete)
            XCTAssertEqual(fixture.persistence.writes, 0)
        }
    }

    func testCancelledSignInRetainsLateCredentialsOnlyForCleanup() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        await fixture.transport.holdNext(path: "/api/accounts/oauth/token")
        let signIn = Task { try await fixture.signIn() }
        await fixture.transport.waitUntilHeld()
        signIn.cancel()
        await fixture.transport.release()
        do { _ = try await signIn.value; XCTFail("Cancelled sign-in activated") }
        catch { XCTAssertTrue(error is CancellationError) }
        let state = await fixture.session.state
        XCTAssertEqual(state, .cleanupIncomplete)
        XCTAssertEqual(fixture.persistence.writes, 0)
        do { _ = try await fixture.session.models(); XCTFail("Cancelled credentials used") } catch {}
        try await fixture.session.disconnect()
        let finalState = await fixture.session.state
        XCTAssertEqual(finalState, .signedOut)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.last?.url?.path, "/revoke")
    }

    func testCancellationDuringDiscoveryPreventsTokenExchange() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        await fixture.transport.holdNext(path: "/keys")
        let signIn = Task { try await fixture.signIn() }
        await fixture.transport.waitUntilHeld()
        signIn.cancel()
        await fixture.transport.release()
        do { _ = try await signIn.value; XCTFail("Cancelled sign-in continued") }
        catch { XCTAssertTrue(error is CancellationError) }
        let requests = await fixture.transport.requests, state = await fixture.session.state
        XCTAssertFalse(requests.contains { $0.url == NativeChatGPTProtocolClient.tokenURL })
        XCTAssertEqual(state, .signedOut)
        XCTAssertEqual(fixture.persistence.writes, 0)
    }

    func testUnrelatedCallbackDoesNotDiscardTheOwnedAttempt() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        _ = try await fixture.session.begin(fixture.attempt())
        let wrong = URL(string: fixture.redirect.absoluteString + "?state=wrong&code=unrelated")!
        do { _ = try await fixture.session.complete(callback: wrong); XCTFail("Wrong state accepted") } catch {}
        let state = await fixture.session.state, requests = await fixture.transport.requests
        XCTAssertEqual(state, .authorizing); XCTAssertEqual(requests.count, 0)
        let identity = try await fixture.session.complete(callback: fixture.callback())
        XCTAssertEqual(identity.subject, "account-A")
    }

    func testDiscoveryFailureBeforeRotationCanRecoverAndRevoke() async throws {
        let fixture = try NativeChatGPTSessionFixture(); _ = try await fixture.signIn()
        fixture.clock.advance(61)
        await fixture.transport.failNextDiscovery()
        do { try await fixture.session.refresh(); XCTFail("Discovery failure ignored") } catch {}
        let state = await fixture.session.state
        XCTAssertEqual(state, .ready)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.filter { $0.url == NativeChatGPTProtocolClient.tokenURL }.count, 1)
        try await fixture.session.disconnect()
        let finalState = await fixture.session.state
        XCTAssertEqual(finalState, .signedOut)
    }

    func testConfirmedTokenRejectionRequiresAuthorizationButDoesNotInventLostRotation() async throws {
        let fixture = try NativeChatGPTSessionFixture(); _ = try await fixture.signIn()
        fixture.clock.advance(61)
        await fixture.transport.rejectTokenRequest()
        do { try await fixture.session.refresh(); XCTFail("Rejected rotation accepted") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .tokenRejected) }
        let state = await fixture.session.state
        XCTAssertEqual(state, .authorizationRequired)
        try await fixture.session.disconnect()
        let finalState = await fixture.session.state
        XCTAssertEqual(finalState, .signedOut)
    }

    func testTwoAccountsUseTheirOwnCatalogAndCapturedRunToken() async throws {
        let a = try NativeChatGPTSessionFixture(subject: "account-A", accessToken: "access-A")
        let b = try NativeChatGPTSessionFixture(subject: "account-B", accessToken: "access-B")
        _ = try await a.signIn(); _ = try await b.signIn()
        let admission = try await a.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        _ = try await b.session.models()
        let token = try await a.session.consume(admission)
        XCTAssertEqual(token, "access-A")
        XCTAssertEqual(admission.identity.subject, "account-A")
        let aRequests = await a.transport.requests, bRequests = await b.transport.requests
        XCTAssertEqual(aRequests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer access-A")
        XCTAssertEqual(bRequests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer access-B")
        do { _ = try await a.session.consume(admission); XCTFail("Admission replayed") } catch {}
        do { _ = try await a.session.prepareRun(modelID: "unknown", minimumValidity: 10); XCTFail("Fallback admitted") } catch {}
        do { _ = try await a.session.prepareRun(modelID: "new-model", reasoningEffort: "high", minimumValidity: 10); XCTFail("Invented reasoning admitted") } catch {}
        await a.session.settle(admission.id, confirmed: true)
    }

    func testLateCatalogAfterDisconnectIsRejectedAndNeverRecreatesAccount() async throws {
        let fixture = try NativeChatGPTSessionFixture(); _ = try await fixture.signIn()
        await fixture.transport.holdNext(path: "/v1/models")
        let catalog = Task { try await fixture.session.models() }
        await fixture.transport.waitUntilHeld()
        let disconnect = Task { try await fixture.session.disconnect() }
        try await fixture.waitForState(.revoking)
        let before = await fixture.transport.requests
        XCTAssertFalse(before.contains { $0.url?.path == "/revoke" })
        XCTAssertNotNil(fixture.persistence.saved)
        await fixture.transport.release()
        do { _ = try await catalog.value; XCTFail("Stale catalog published") }
        catch { XCTAssertTrue(error is CancellationError) }
        try await disconnect.value
        let state = await fixture.session.state
        XCTAssertEqual(state, .signedOut)
        XCTAssertNil(fixture.persistence.saved)
    }

    func testConcurrentRefreshCoalescesAndInvalidatesOldAdmission() async throws {
        let fixture = try NativeChatGPTSessionFixture(); _ = try await fixture.signIn()
        let old = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        fixture.clock.advance(61)
        await fixture.transport.refreshResponse()
        await fixture.transport.holdNext(path: "/api/accounts/oauth/token")
        let first = Task { try await fixture.session.refresh() }
        await fixture.transport.waitUntilHeld()
        let second = Task { try await fixture.session.refresh() }
        await Task.yield()
        await fixture.transport.release()
        try await first.value; try await second.value
        XCTAssertEqual(fixture.persistence.writes, 2)
        XCTAssertEqual(fixture.persistence.saved?.accessToken, "rotated-access")
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.filter { $0.url == NativeChatGPTProtocolClient.tokenURL }.count, 2)
        do { _ = try await fixture.session.consume(old); XCTFail("Old epoch admitted") } catch {}
        _ = try await fixture.session.models()
        let last = await fixture.transport.requests.last
        XCTAssertEqual(last?.value(forHTTPHeaderField: "Authorization"), "Bearer rotated-access")
        let refresh = try XCTUnwrap(requests.last(where: { $0.url == NativeChatGPTProtocolClient.tokenURL }))
        let form = String(data: try XCTUnwrap(refresh.httpBody), encoding: .utf8)!
        XCTAssertTrue(form.contains("grant_type=refresh_token")); XCTAssertFalse(form.contains("scope="))
    }

    func testDisconnectJoinsRotationAndRevokesTheNewTokenWithoutPublication() async throws {
        let fixture = try NativeChatGPTSessionFixture(); _ = try await fixture.signIn()
        fixture.clock.advance(61); await fixture.transport.refreshResponse()
        await fixture.transport.holdNext(path: "/api/accounts/oauth/token")
        let refresh = Task { try await fixture.session.refresh() }
        await fixture.transport.waitUntilHeld()
        let disconnect = Task { try await fixture.session.disconnect() }
        try await fixture.waitForState(.revoking)
        await fixture.transport.release()
        do { try await refresh.value; XCTFail("Rotation published after disconnect") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .staleOperation) }
        try await disconnect.value
        let requests = await fixture.transport.requests
        let revoke = try XCTUnwrap(requests.last)
        XCTAssertEqual(revoke.url?.path, "/revoke")
        XCTAssertTrue(String(data: try XCTUnwrap(revoke.httpBody), encoding: .utf8)!.contains("token=rotated-refresh"))
        XCTAssertEqual(fixture.persistence.writes, 2)
        XCTAssertNil(fixture.persistence.saved)
    }

    func testUncertainRefreshDoesNotRetryOrClaimConfirmedSignOut() async throws {
        let fixture = try NativeChatGPTSessionFixture(); _ = try await fixture.signIn()
        fixture.clock.advance(61)
        await fixture.transport.failTokenRequest()
        do { try await fixture.session.refresh(); XCTFail("Lost response accepted") } catch {}
        let count = await fixture.transport.requests.count
        do { try await fixture.session.refresh(); XCTFail("Uncertain rotation retried") } catch {}
        do { _ = try await fixture.session.models(); XCTFail("Uncertain account used") } catch {}
        do { try await fixture.session.disconnect(); XCTFail("Unknown successor called revoked") } catch {}
        let after = await fixture.transport.requests.count, state = await fixture.session.state
        XCTAssertEqual(after, count)
        XCTAssertEqual(state, .cleanupIncomplete)
        XCTAssertNotNil(fixture.persistence.saved)
    }

    func testUnrecognizedTimingExtensionDoesNotBlockRenewalAtExpiry() async throws {
        for value: Any in [123, 1_800_000_000_000, "opaque", NSNull(), ["unit": "unspecified"]] {
            let fixture = try NativeChatGPTSessionFixture()
            await fixture.transport.changeTokenResponse(["earliest_refresh_at": value])
            _ = try await fixture.signIn()
            let credentials = try XCTUnwrap(fixture.persistence.saved)
            XCTAssertFalse(credentials.hasUnqualifiedRefreshTiming)
            fixture.clock.advance(59)
            let count = await fixture.transport.requests.count
            try await fixture.session.refresh()
            do { _ = try await fixture.client.refresh(credentials); XCTFail("Early renewal admitted") }
            catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
            let beforeExpiry = await fixture.transport.requests.count
            XCTAssertEqual(beforeExpiry, count)
            fixture.clock.advance(1)
            await fixture.transport.refreshResponse()
            try await fixture.session.refresh()
            XCTAssertEqual(fixture.persistence.saved?.accessToken, "rotated-access")
            XCTAssertEqual(fixture.persistence.saved?.hasUnqualifiedRefreshTiming, false)
            let requests = await fixture.transport.requests
            XCTAssertEqual(requests.dropFirst(count).filter { $0.httpMethod == "POST" }.count, 1)
            try await fixture.session.retire()
        }
    }

    func testFailedPersistenceBlocksAdmission() async throws {
        let failed = try NativeChatGPTSessionFixture(); failed.persistence.failWrites = true
        do { _ = try await failed.signIn(); XCTFail("Unpersisted account published") } catch {}
        do { _ = try await failed.session.models(); XCTFail("Unpersisted token used") } catch {}
    }

    func testFailedSettlementCannotReleaseAnInFlightDisconnectOwner() async throws {
        let fixture = try NativeChatGPTSessionFixture(); _ = try await fixture.signIn()
        let run = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        _ = try await fixture.session.consume(run)
        await fixture.transport.holdNext(path: "/v1/models")
        let catalog = Task { try await fixture.session.models() }
        await fixture.transport.waitUntilHeld()
        let disconnect = Task { try await fixture.session.disconnect() }
        try await fixture.waitForState(.revoking)
        await fixture.session.settle(run.id, confirmed: false)
        let state = await fixture.session.state
        XCTAssertEqual(state, .revoking)
        do { try await fixture.session.disconnect(); XCTFail("Concurrent disconnect admitted") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        await fixture.session.settle(run.id, confirmed: true)
        await fixture.transport.release()
        _ = await catalog.result
        try await disconnect.value
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.filter { $0.url?.path == "/revoke" }.count, 1)
        XCTAssertEqual(fixture.persistence.writes, 2)
        let successor = try await fixture.signIn()
        XCTAssertEqual(successor.subject, "account-A")
        XCTAssertNotNil(fixture.persistence.saved)
        let successorState = await fixture.session.state
        XCTAssertEqual(successorState, .ready)
    }

    func testUnsettledRunBlocksSignOutAndRevocationFailureRetainsOwnership() async throws {
        let fixture = try NativeChatGPTSessionFixture(); _ = try await fixture.signIn()
        let run = try await fixture.session.prepareRun(modelID: "new-model", minimumValidity: 10)
        _ = try await fixture.session.consume(run)
        await fixture.session.settle(run.id, confirmed: false)
        do { try await fixture.session.disconnect(); XCTFail("Unsettled run forgotten") } catch {}
        await fixture.session.settle(run.id, confirmed: true)
        await fixture.transport.failRevocation()
        do { try await fixture.session.disconnect(); XCTFail("Failed revoke called signed out") } catch {}
        let state = await fixture.session.state
        XCTAssertEqual(state, .cleanupIncomplete)
        XCTAssertNotNil(fixture.persistence.saved)
    }
}

struct NativeChatGPTSessionFixture {
    let clock = SessionClock()
    let transport: SessionTransport
    let client: NativeChatGPTProtocolClient
    let session: NativeChatGPTAccountSession
    let persistence = SessionPersistence()
    let nonce = String(repeating: "n", count: 43), state = String(repeating: "s", count: 43)
    let verifier = String(repeating: "v", count: 43)
    let redirect = URL(string: "http://127.0.0.1:54321/auth/callback")!
    init(subject: String = "account-A", accessToken: String = "synthetic-access") throws {
        let signing = try NativeChatGPTSigningFixture()
        let token = try signing.token(["iss": "https://auth.openai.com", "aud": "oaiapp_fixture", "sub": subject,
            "nonce": nonce, "iat": clock.now().timeIntervalSince1970, "exp": clock.now().timeIntervalSince1970 + 3600])
        transport = SessionTransport(jwks: signing.jwks, idToken: token, accessToken: accessToken)
        let clock = clock, persistence = persistence
        client = NativeChatGPTProtocolClient(transport: transport, now: { clock.now() })
        session = NativeChatGPTAccountSession(fixtureClient: client, catalog: NativeChatGPTCatalogClient(transport: transport),
            persist: { try persistence.save($0) }, now: { clock.now() })
    }
    func attempt() throws -> NativeChatGPTAuthorizationAttempt {
        try NativeChatGPTAuthorizationAttempt(hostID: "urn:uuid:45D47790-8C43-4C3D-A09D-749FD314DBA2", redirectURI: redirect,
            state: state, nonce: nonce, codeVerifier: verifier, expiresAt: clock.now().addingTimeInterval(300))
    }
    func callback() -> URL {
        URL(string: redirect.absoluteString + "?state=" + state + "&client_id=oaiapp_fixture&code=fixture%2Bcode%26value")!
    }
    func code() throws -> NativeChatGPTAuthorizationCode {
        var attempt = try attempt(); return try attempt.consumeCallback(callback(), now: clock.now())
    }
    func waitForState(_ state: NativeChatGPTAccountSession.State) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await session.state != state {
            guard ContinuousClock.now < deadline else { throw NativeChatGPTSessionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func signIn() async throws -> NativeChatGPTAccountIdentity {
        _ = try await session.begin(attempt()); return try await session.complete(callback: callback())
    }
}

final class SessionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}
final class SessionPersistence: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NativeChatGPTCredentials?, count = 0, failure = false
    var saved: NativeChatGPTCredentials? { lock.withLock { value } }
    var writes: Int { lock.withLock { count } }
    var failWrites: Bool {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    func save(_ credentials: NativeChatGPTCredentials?) throws {
        try lock.withLock {
            if failure { throw NativeChatGPTSessionError.cleanupIncomplete }
            value = credentials; count += 1
        }
    }
}
actor SessionTransport: NativeHTTPTransport {
    private let jwks: Data
    private var token: [String: Any]
    private var discovery: [String: String] = ["issuer": "https://auth.openai.com",
        "authorization_endpoint": "https://auth.openai.com/api/accounts/authorize",
        "token_endpoint": "https://auth.openai.com/api/accounts/oauth/token",
        "jwks_uri": "https://auth.openai.com/keys", "revocation_endpoint": "https://auth.openai.com/revoke"]
    private var tokenFailure = false, revocationFailure = false, discoveryFailure = false, jwksFailure = false, tokenRejection = false
    private var heldPath: String?, releaseContinuation: CheckedContinuation<Void, Never>?
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var requests: [URLRequest] = []
    init(jwks: Data, idToken: String, accessToken: String) {
        self.jwks = jwks
        token = ["access_token": accessToken, "refresh_token": "synthetic-refresh", "id_token": idToken,
                 "token_type": "Bearer", "expires_in": 60, "scope": NativeChatGPTAuthorizationAttempt.scopes]
    }
    func replaceDiscovery(_ fields: [String: String]) { discovery.merge(fields) { _, new in new } }
    func changeTokenResponse(_ fields: [String: Any]) { token.merge(fields) { _, new in new } }
    func refreshResponse() {
        token["access_token"] = "rotated-access"; token["refresh_token"] = "rotated-refresh"
        token.removeValue(forKey: "id_token"); token.removeValue(forKey: "scope")
    }
    func failTokenRequest() { tokenFailure = true }
    func rejectTokenRequest() { tokenRejection = true }
    func failNextDiscovery() { discoveryFailure = true }
    func failNextJWKS() { jwksFailure = true }
    func failRevocation() { revocationFailure = true }
    func holdNext(path: String) { heldPath = path }
    func waitUntilHeld() async {
        if releaseContinuation != nil { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() { releaseContinuation?.resume(); releaseContinuation = nil }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        let url = request.url!, path = url.path
        if path == heldPath {
            heldPath = nil
            await withCheckedContinuation { continuation in
                releaseContinuation = continuation
                waiting.forEach { $0.resume() }; waiting.removeAll()
            }
        }
        let data: Data
        switch path {
        case "/.well-known/openid-configuration":
            if discoveryFailure { discoveryFailure = false; throw NativeChatGPTSessionError.requestFailed }
            data = try JSONSerialization.data(withJSONObject: discovery)
        case "/keys":
            if jwksFailure { jwksFailure = false; throw NativeChatGPTSessionError.requestFailed }
            data = jwks
        case "/api/accounts/oauth/token":
            if tokenFailure { throw NativeChatGPTSessionError.requestFailed }
            if tokenRejection { return NativeHTTPResult(statusCode: 400, url: url, mimeType: "application/json",
                data: Data(#"{"error":"invalid_grant"}"#.utf8)) }
            data = try JSONSerialization.data(withJSONObject: token)
        case "/revoke":
            if revocationFailure { throw NativeChatGPTSessionError.requestFailed }
            data = Data()
        case "/v1/models":
            data = Data(#"{"models":[{"slug":"new-model","display_name":"Synthetic model","visibility":"list"}]}"#.utf8)
        default: throw NativeChatGPTSessionError.invalidResponse
        }
        return NativeHTTPResult(statusCode: 200, url: url, mimeType: "application/json", data: data)
    }
}
