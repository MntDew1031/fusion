import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeHostedHandshakeTests: XCTestCase {
    func testCheckedInHandshakeOverPhysicalLoopbackStub() async throws {
        let body = try JSONSerialization.data(withJSONObject: fixtureObject())
        let server = try await AdmissionLoopbackServer(body: String(decoding: body, as: UTF8.self))
        let issuer = try NativeIssuer("https://fusion.example")
        let client = URLSessionNativeHostedHandshakeClient(transport: HostedLoopbackTransport(port: server.port))
        let token = try NativeAccessToken("fna1_" + String(repeating: "S", count: 43))
        let handshake = try await client.handshake(issuer: issuer, accessToken: token)
        XCTAssertEqual(handshake.serverVersion, "0.19.10")
        XCTAssertTrue(handshake.isCompatible)
        XCTAssertEqual(server.requestCount, 1)
        XCTAssertTrue(server.text.hasPrefix("GET /api/native/v1/handshake HTTP/"))
        XCTAssertTrue(server.text.lowercased().contains("x-fusion-hosted-protocol: 1"))
        XCTAssertTrue(server.sawAuthorization)
    }

    func testAccountProtocolCheckMakesOneHandshakeAndNoEventRequests() async throws {
        let fixture = try Fixture()
        fixture.hosted.checkConnection(checkEvents: false)
        await fixture.hosted.waitForCurrentOperation()
        fixture.hosted.checkConnection(checkEvents: false)
        await fixture.hosted.waitForCurrentOperation()
        XCTAssertTrue(fixture.hosted.handshake?.isCompatible == true)
        XCTAssertFalse(fixture.hosted.hasError)
        let requests = await fixture.transport.requests
        let events = await fixture.stream.calls
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(events, 0)
    }

    func testCheckedInHandshakeNegotiatesBeforeEventsAndCachesForSession() async throws {
        let fixture = try Fixture()
        fixture.hosted.checkConnection()
        fixture.hosted.checkConnection()
        await fixture.hosted.waitForCurrentOperation()
        XCTAssertEqual(fixture.hosted.handshake?.serverVersion, "0.19.10")
        XCTAssertEqual(fixture.hosted.handshake?.protocolVersion, 1)
        XCTAssertEqual(fixture.hosted.handshake?.minClientProtocol, 1)
        XCTAssertEqual(fixture.hosted.handshake?.maxClientProtocol, 1)
        XCTAssertEqual(fixture.hosted.handshake?.capabilities, ["hosted-events", "typed-chat-events"])
        XCTAssertTrue(fixture.hosted.receivedReady)
        XCTAssertTrue(fixture.hosted.receivedFinish)
        XCTAssertFalse(fixture.hosted.hasError)
        fixture.hosted.checkConnection()
        await fixture.hosted.waitForCurrentOperation()
        let requests = await fixture.transport.requests
        let calls = await fixture.stream.calls
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(calls, 2)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url, fixture.grant.session.issuer.endpoint("/api/native/v1/handshake"))
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Hosted-Protocol"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + fixture.grant.accessToken.rawValue)
        XCTAssertFalse(request.httpShouldHandleCookies)
    }

    func testOutOfRangeAndSelectedVersionMismatchBlockSubsequentCalls() async throws {
        for (fields, message) in [
            (["minClientProtocol": 2, "maxClientProtocol": 3], "Update Fusion Mac"),
            (["protocolVersion": 2], "Update Fusion Mac"),
            (["minClientProtocol": 0, "maxClientProtocol": 0], "Update the Fusion server"),
            (["protocolVersion": 0], "Update the Fusion server")
        ] {
            var object = try fixtureObject()
            fields.forEach { object[$0.key] = $0.value }
            let fixture = try Fixture(data: JSONSerialization.data(withJSONObject: object))
            fixture.hosted.checkConnection()
            await fixture.hosted.waitForCurrentOperation()
            fixture.hosted.checkConnection()
            await fixture.hosted.waitForCurrentOperation()
            XCTAssertTrue(fixture.hosted.isBlocked)
            XCTAssertTrue(fixture.hosted.notice?.contains(message) == true)
            XCTAssertEqual(fixture.hosted.handshake?.serverVersion, "0.19.10")
            let requests = await fixture.transport.requests
            let calls = await fixture.stream.calls
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(calls, 0)
        }
    }

    func testCheckedInHTTP426RefusalsBlockHandshakeAndEveryLaterCall() async throws {
        let root = try fixtureRoot()
        let refusals = try XCTUnwrap(root["refusals"] as? [[String: Any]])
        for refusal in refusals {
            let body = try XCTUnwrap(refusal["response"])
            let fixture = try Fixture(data: JSONSerialization.data(withJSONObject: body), status: 426)
            fixture.hosted.checkConnection()
            await fixture.hosted.waitForCurrentOperation()
            fixture.hosted.checkConnection()
            await fixture.hosted.waitForCurrentOperation()
            XCTAssertTrue(fixture.hosted.isBlocked)
            XCTAssertTrue(fixture.hosted.notice?.contains("Update Fusion Mac or the server") == true)
            XCTAssertNil(fixture.hosted.handshake)
            let requests = await fixture.transport.requests
            let calls = await fixture.stream.calls
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(calls, 0)
        }
    }

    func testHTTP426BoundsRefineUpdateNoticeWithoutShowingRemoteMessage() async throws {
        for (minimum, maximum, message) in [(2, 3, "Update Fusion Mac"), (0, 0, "Update the Fusion server"), (3, 2, "Update Fusion Mac or the server")] {
            let body: [String: Any] = ["protocolVersion": 1, "minClientProtocol": minimum, "maxClientProtocol": maximum,
                "error": ["code": "unsupported_protocol", "message": "SECRET remote diagnostic", "retryable": false]]
            let fixture = try Fixture(data: JSONSerialization.data(withJSONObject: body), status: 426)
            fixture.hosted.checkConnection()
            await fixture.hosted.waitForCurrentOperation()
            fixture.hosted.update(fixture.grant)
            fixture.hosted.checkConnection()
            await fixture.hosted.waitForCurrentOperation()
            XCTAssertTrue(fixture.hosted.isBlocked)
            XCTAssertTrue(fixture.hosted.notice?.contains(message) == true)
            XCTAssertFalse(fixture.hosted.notice?.contains("SECRET") == true)
            let requests = await fixture.transport.requests
            let calls = await fixture.stream.calls
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual(calls, 0)
        }
    }

    func testEventHTTP426BlocksSessionEvenAfterSuccessfulHandshake() async throws {
        let fixture = try Fixture(streamError: .updateRequired)
        fixture.hosted.checkConnection()
        await fixture.hosted.waitForCurrentOperation()
        fixture.hosted.checkConnection()
        await fixture.hosted.waitForCurrentOperation()
        XCTAssertTrue(fixture.hosted.isBlocked)
        XCTAssertEqual(fixture.hosted.handshake?.serverVersion, "0.19.10")
        let requests = await fixture.transport.requests
        let calls = await fixture.stream.calls
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(calls, 1)
    }

    func testUnknownFieldsAreIgnoredButMalformedOrMissingFieldsCannotAuthorizeEvents() async throws {
        var future = try fixtureObject()
        future["future"] = ["value": true]
        XCTAssertTrue(try NativeHostedHandshake.decode(JSONSerialization.data(withJSONObject: future)).isCompatible)
        for field in ["serverVersion", "protocolVersion", "minClientProtocol", "maxClientProtocol", "capabilities"] {
            var object = try fixtureObject()
            object.removeValue(forKey: field)
            let fixture = try Fixture(data: JSONSerialization.data(withJSONObject: object))
            fixture.hosted.checkConnection()
            await fixture.hosted.waitForCurrentOperation()
            XCTAssertTrue(fixture.hosted.hasError)
            XCTAssertNil(fixture.hosted.handshake)
            let calls = await fixture.stream.calls
            XCTAssertEqual(calls, 0)
        }
        for replacement in [true, "1", -1] as [Any] {
            var object = try fixtureObject(); object["protocolVersion"] = replacement
            XCTAssertThrowsError(try NativeHostedHandshake.decode(JSONSerialization.data(withJSONObject: object)))
        }
    }

    func testMissingCapabilityDoesNotGrantEventAccess() async throws {
        var object = try fixtureObject(); object["capabilities"] = ["typed-chat-events"]
        let fixture = try Fixture(data: JSONSerialization.data(withJSONObject: object))
        fixture.hosted.checkConnection()
        await fixture.hosted.waitForCurrentOperation()
        XCTAssertTrue(fixture.hosted.hasError)
        let calls = await fixture.stream.calls
        XCTAssertEqual(calls, 0)
    }

    func testInvalidatedSessionCannotPublishLateNegotiationOrStartEvents() async throws {
        let fixture = try Fixture(hold: true)
        fixture.hosted.checkConnection()
        await fixture.transport.waitForRequest()
        fixture.hosted.invalidate()
        await fixture.transport.release()
        fixture.hosted.checkConnection()
        XCTAssertNil(fixture.hosted.handshake)
        XCTAssertFalse(fixture.hosted.isRunning)
        let calls = await fixture.stream.calls
        XCTAssertEqual(calls, 0)
    }

    func testRefreshKeepsBlockedDecisionAndNewSessionStartsUnnegotiated() async throws {
        let fixture = try Fixture(status: 426)
        fixture.hosted.checkConnection()
        await fixture.hosted.waitForCurrentOperation()
        fixture.hosted.update(fixture.grant)
        fixture.hosted.checkConnection()
        XCTAssertTrue(fixture.hosted.isBlocked)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.count, 1)
        let fresh = NativeHostedSession(grant: fixture.grant, client: URLSessionNativeHostedHandshakeClient(transport: fixture.transport), stream: fixture.stream)
        XCTAssertNil(fresh.handshake)
        XCTAssertFalse(fresh.isBlocked)
    }

    func testRefreshUsesReplacementTokenWithoutRenegotiatingVerifiedSession() async throws {
        let fixture = try Fixture()
        fixture.hosted.checkConnection()
        await fixture.hosted.waitForCurrentOperation()
        let replacement = try NativeSessionGrant(session: fixture.grant.session,
            accessToken: NativeAccessToken("fna1_" + String(repeating: "B", count: 43)))
        fixture.hosted.update(replacement)
        fixture.hosted.checkConnection()
        await fixture.hosted.waitForCurrentOperation()
        let requests = await fixture.transport.requests
        let tokens = await fixture.stream.tokens
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(tokens, [fixture.grant.accessToken, replacement.accessToken])
    }

    func testExpiredSessionAndRedirectResponseNeverStartEvents() async throws {
        let expired = try Fixture(now: { .distantFuture })
        expired.hosted.checkConnection()
        let requests = await expired.transport.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertTrue(expired.hosted.hasError)
        let redirected = try Fixture(responseURL: URL(string: "https://other.example/api/native/v1/handshake")!)
        redirected.hosted.checkConnection()
        await redirected.hosted.waitForCurrentOperation()
        XCTAssertTrue(redirected.hosted.hasError)
        let calls = await redirected.stream.calls
        XCTAssertEqual(calls, 0)
    }

    @MainActor private struct Fixture {
        let grant: NativeSessionGrant
        let transport: HandshakeTransport
        let stream: EventStub
        let hosted: NativeHostedSession

        init(data: Data? = nil, status: Int = 200, streamError: NativeHostedError? = nil, hold: Bool = false,
             now: @escaping @Sendable () -> Date = { Date() }, responseURL: URL? = nil) throws {
            let issuer = try NativeIssuer("https://fusion.example")
            grant = try NativeSessionGrant(session: NativeSession(issuer: issuer, sessionId: UUID(),
                account: NativeAccount(ownerId: "owner", displayName: "Fixture", email: "fixture@example.com"),
                expiresAt: Date().addingTimeInterval(600), capabilities: NativeCapability.allCases),
                accessToken: NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
            transport = try HandshakeTransport(data: data ?? JSONSerialization.data(withJSONObject: fixtureObject()),
                                               status: status, hold: hold, responseURL: responseURL)
            stream = EventStub(transport: transport, error: streamError)
            hosted = NativeHostedSession(grant: grant, client: URLSessionNativeHostedHandshakeClient(transport: transport), stream: stream, now: now)
        }
    }
}

private func fixtureRoot() throws -> [String: Any] {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let data = try Data(contentsOf: root.appendingPathComponent("tests/fixtures/hosted-protocol-v1.json"))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func fixtureObject() throws -> [String: Any] { try XCTUnwrap(fixtureRoot()["handshake"] as? [String: Any]) }

private actor HandshakeTransport: NativeHTTPTransport {
    let data: Data
    let status: Int
    let hold: Bool
    let responseURL: URL?
    private(set) var requests: [URLRequest] = []
    private var waiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    init(data: Data, status: Int, hold: Bool, responseURL: URL?) {
        self.data = data; self.status = status; self.hold = hold; self.responseURL = responseURL
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        waiter?.resume(); waiter = nil
        if hold { await withCheckedContinuation { releaseWaiter = $0 } }
        return NativeHTTPResult(statusCode: status, url: responseURL ?? request.url!, mimeType: "application/json", data: data)
    }
    func waitForRequest() async { if requests.isEmpty { await withCheckedContinuation { waiter = $0 } } }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
}

private actor EventStub: NativeHostedEventStreaming {
    let transport: HandshakeTransport
    let error: NativeHostedError?
    private(set) var calls = 0
    private(set) var tokens: [NativeAccessToken] = []
    init(transport: HandshakeTransport, error: NativeHostedError?) { self.transport = transport; self.error = error }
    func events(issuer: NativeIssuer, accessToken: NativeAccessToken,
                onEvent: @escaping @Sendable (NativeHostedEvent) async throws -> Void) async throws {
        let handshakes = await transport.requests
        guard !handshakes.isEmpty else { throw NativeHostedError.invalidResponse }
        calls += 1
        tokens.append(accessToken)
        if let error { throw error }
        try await onEvent(.ready)
        try await onEvent(.finish)
    }
}

/// Relay only the synthetic request to a real local HTTP stub. The production
/// issuer remains HTTPS and uses its normal exact response-origin validation.
private struct HostedLoopbackTransport: NativeHTTPTransport {
    let port: UInt16

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        guard let original = request.url, original.absoluteString == "https://fusion.example/api/native/v1/handshake",
              let target = URL(string: "http://127.0.0.1:\(port)/api/native/v1/handshake")
        else { throw NativeHostedError.invalidResponse }
        var local = request
        local.url = target
        let response = try await CookieFreeNativeHTTPTransport().send(local, maximumResponseBytes: maximumResponseBytes)
        guard response.url == target else { throw NativeHostedError.invalidResponse }
        return NativeHTTPResult(statusCode: response.statusCode, url: original, mimeType: response.mimeType, data: response.data)
    }
}
