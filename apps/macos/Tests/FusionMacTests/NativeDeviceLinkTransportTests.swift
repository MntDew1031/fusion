import Foundation
import FusionCore
import LocalAuthentication
import Security
import XCTest
@testable import FusionMac

final class NativeDeviceLinkTransportTests: XCTestCase {
    private let relayLink = String(repeating: "A", count: 32)
    private let delivery = "29a8e779-3208-4067-ad53-68b203b61631"
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 0) }

    func testRelayEventsAreStrictAndReadyMustComeFirst() throws {
        var outOfOrder = NativeDeviceLinkSSEDecoder()
        _ = try outOfOrder.receive("event: claimed")
        _ = try outOfOrder.receive("data: {\"id\":\"\(delivery)\",\"linkId\":\"\(relayLink)\"}")
        XCTAssertThrowsError(try outOfOrder.receive(""))

        var decoder = try readyDecoder()
        XCTAssertTrue(decoder.isComplete)
        XCTAssertNil(try decoder.receive(": heartbeat"))
        XCTAssertNil(try decoder.receive(""))
        _ = try decoder.receive("event: frame")
        _ = try decoder.receive("data: {\"id\":\"\(delivery)\",\"linkId\":\"\(relayLink)\",\"frame\":\"YQ\"}")
        XCTAssertEqual(try decoder.receive(""), .frame(id: delivery, linkID: relayLink, frame: "YQ"))
        _ = try decoder.receive("event: revoked")
        _ = try decoder.receive("data: {\"id\":\"\(delivery)\",\"id\":\"\(delivery)\",\"linkId\":\"\(relayLink)\"}")
        XCTAssertThrowsError(try decoder.receive(""))
    }

    func testNoncanonicalFrameAndUnknownFieldsAreRejected() throws {
        for data in [
            "{\"id\":\"\(delivery)\",\"linkId\":\"\(relayLink)\",\"frame\":\"YR\"}",
            "{\"id\":\"\(delivery)\",\"linkId\":\"\(relayLink)\",\"frame\":\"YQ\",\"extra\":true}",
        ] {
            var decoder = try readyDecoder()
            _ = try decoder.receive("event: frame")
            _ = try decoder.receive("data: " + data)
            XCTAssertThrowsError(try decoder.receive(""))
        }
    }

    func testPresenceEventsRequireNegotiationAndStrictFields() throws {
        var decoder = try readyDecoder(supportsPresence: true)
        _ = try decoder.receive("event: presence")
        _ = try decoder.receive("data: {\"linkId\":\"\(relayLink)\",\"connected\":false}")
        XCTAssertEqual(try decoder.receive(""), .presence(linkID: relayLink, connected: false))
        _ = try decoder.receive("event: frame")
        _ = try decoder.receive("data: {\"id\":\"\(delivery)\",\"linkId\":\"\(relayLink)\",\"frame\":\"YQ\"}")
        XCTAssertEqual(try decoder.receive(""), .frame(id: delivery, linkID: relayLink, frame: "YQ"))

        var beforeReady = NativeDeviceLinkSSEDecoder(supportsPresence: true)
        _ = try beforeReady.receive("event: presence")
        _ = try beforeReady.receive("data: {\"linkId\":\"\(relayLink)\",\"connected\":true}")
        XCTAssertThrowsError(try beforeReady.receive(""))

        var plain = try readyDecoder()
        _ = try plain.receive("event: presence")
        _ = try plain.receive("data: {\"linkId\":\"\(relayLink)\",\"connected\":true}")
        XCTAssertThrowsError(try plain.receive(""))

        for (event, data) in [
            ("presence", "{\"linkId\":\"\(relayLink)\",\"connected\":1}"),
            ("presence", "{\"linkId\":\"\(relayLink)\",\"connected\":true,\"id\":\"\(delivery)\"}"),
            ("presence", "{\"linkId\":\"invalid\",\"connected\":true}"),
            ("future", "{\"linkId\":\"\(relayLink)\",\"id\":\"\(delivery)\"}"),
        ] {
            var decoder = try readyDecoder(supportsPresence: true)
            _ = try decoder.receive("event: " + event)
            _ = try decoder.receive("data: " + data)
            XCTAssertThrowsError(try decoder.receive("")) { error in
                XCTAssertEqual(error as? NativeDeviceLinkRelayError, .invalidResponse)
            }
        }
    }

    func testRelayWritesOnlyExpectedRoutingFieldsAndValidatesBinding() async throws {
        let grant = try makeGrant(scope: [.deviceLink])
        let expectedBinding = NativeDeviceLinkRelay(grant: grant, authorize: {}, now: now).binding.accountBinding
        let fixtures = DeviceLinkTestHTTP([
            (201, "{\"linkId\":\"\(relayLink)\",\"accountBinding\":\"\(expectedBinding)\",\"expiresAt\":\"1970-01-01T00:05:00.000Z\"}"),
            (202, "{\"id\":\"\(delivery)\"}"),
            (200, "{\"acknowledged\":true}"),
            (201, "{\"linkId\":\"\(relayLink)\",\"accountBinding\":\"other\",\"expiresAt\":\"1970-01-01T00:05:00.000Z\"}"),
            (410, "{\"error\":{\"code\":\"device_link_revoked\",\"message\":\"remote text\"}}"),
        ])
        let relay = NativeDeviceLinkRelay(grant: grant, transport: fixtures, authorize: {}, now: now)
        let offer = try await relay.offer()
        XCTAssertEqual(offer.linkID, relayLink)
        XCTAssertEqual(offer.expiresAt, Date(timeIntervalSince1970: 300))
        try await relay.send(linkID: relayLink, frame: "YQ")
        try await relay.acknowledge(id: delivery)
        do { _ = try await relay.offer(); XCTFail("A relay-supplied binding was accepted.") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .invalidResponse) }
        do { try await relay.revoke(linkID: relayLink); XCTFail("A revoked response was accepted as success.") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .http(status: 410, code: .revoked)) }
        let requests = await fixtures.requests
        XCTAssertEqual(requests.count, 5)
        XCTAssertTrue(requests.allSatisfy { request in
            request.url?.query == nil && request.httpMethod == "POST" &&
                request.httpShouldHandleCookies == false &&
                request.value(forHTTPHeaderField: "Authorization") == "Bearer " + grant.accessToken.rawValue
        })
        let body = try XCTUnwrap(requests[1].httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(payload, ["action": "send", "linkId": relayLink, "frame": "YQ"])
    }

    func testMacOffersUseSeparateRelayRoutesAndRequireCapability() async throws {
        let grant = try makeGrant(scope: [.deviceLink])
        let binding = NativeDeviceLinkRelay.accountBinding(for: grant.session)
        let entry = "{\"linkId\":\"\(relayLink)\",\"accountBinding\":\"\(binding)\",\"expiresAt\":\"1970-01-01T00:05:00.000Z\"}"
        let fixtures = DeviceLinkTestHTTP([(201, entry), (200, "{\"offers\":[\(entry)]}"),
                                           (201, entry), (200, "{\"offers\":[\(entry)]}")])
        let legacy = NativeDeviceLinkRelay(grant: grant, transport: fixtures, authorize: {}, now: now)
        do { _ = try await legacy.offerMacPeer(); XCTFail("Legacy relay created a Mac offer") }
        catch let error as NativeDeviceLinkRelayError {
            XCTAssertEqual(error, .http(status: 426, code: .protocolUnsupported))
        }
        do { _ = try await legacy.macPeerOffers(); XCTFail("Legacy relay listed Mac offers") }
        catch let error as NativeDeviceLinkRelayError {
            XCTAssertEqual(error, .http(status: 426, code: .protocolUnsupported))
        }
        let upstream = NativeDeviceLinkRelay(grant: grant, transport: fixtures, authorize: {}, now: now,
                                             supportsMacPeers: true)
        let relay = NativeDeviceLinkStreamMultiplexer(upstream: upstream).makeClient()
        XCTAssertTrue(relay.supportsMacPeers)
        let offered = try await relay.offerMacPeer()
        let listed = try await relay.macPeerOffers()
        XCTAssertEqual(listed, [offered])
        _ = try await relay.offer()
        _ = try await relay.offers()

        let requests = await fixtures.requests
        XCTAssertEqual(requests.count, 4)
        guard requests.count == 4 else { return }
        for (index, expected) in [(0, ["action": "offer", "peer": "macos"]), (2, ["action": "offer"])] {
            let data = try XCTUnwrap(requests[index].httpBody)
            let body = try JSONSerialization.jsonObject(with: data) as? [String: String]
            XCTAssertEqual(body, expected)
        }
        XCTAssertEqual(requests[1].url?.query, "action=mac-offers")
        XCTAssertEqual(requests[3].url?.query, "action=offers")
    }

    func testRelayWithNoConsentSendsNothing() async throws {
        let transport = DeviceLinkTestHTTP([])
        let relay = NativeDeviceLinkRelay(grant: try makeGrant(scope: []), transport: transport,
                                          authorize: {}, now: now)
        do { _ = try await relay.links(); XCTFail("Device linking accepted an unscoped session.") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .sessionUnavailable) }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testNativeCapabilityAdvertisementDoesNotAuthorizeAnEndpoint() async throws {
        let issuer = try NativeIssuer("http://127.0.0.1:3410")
        let core = NativeCapability.allCases.map(\.rawValue)
        let examples: [([String], Bool)] = [
            (core, false),
            (core + ["chat-run-v1", "models-v1"], false),
            (core + ["chat-run-v1", "models-v1", "future-service-v9", "arbitrary.extra"], false),
            (core + ["vault-sync-v1", "chat-sync-v1", "share-v1", "device-link-v2"], false),
            (core + ["device-link-v1"], true),
            (core + ["chat-run-v1", "models-v1", "future-service-v9", "device-link-v1"], true),
        ]
        for (capabilities, advertisesDeviceLink) in examples {
            let transport = DeviceLinkTestHTTP([(200, try discoveryPayload(capabilities, issuer: issuer))])
            let client = URLSessionNativeAuthClient(transport: transport, now: now)
            let descriptor = try await client.capabilities(issuer: issuer)
            XCTAssertEqual(descriptor.advertisesDeviceLink, advertisesDeviceLink)
            XCTAssertEqual(Set(descriptor.capabilities), Set(NativeCapability.allCases))
            XCTAssertEqual(descriptor.capabilities.count, core.count)
        }
    }

    func testDiscoveryRejectsMissingCoreAndDuplicatesBeforeIgnoringExtras() async throws {
        let issuer = try NativeIssuer("http://127.0.0.1:3410")
        let core = NativeCapability.allCases.map(\.rawValue)
        let missingCore = core.indices.map { missing in
            core.enumerated().filter { $0.offset != missing }.map(\.element) + ["device-link-v1", "future-service-v9"]
        }
        let duplicates = [
            core + [core[0]],
            core + ["device-link-v1", "device-link-v1"],
            core + ["models-v1", "models-v1"],
            core + ["future-service-v9", "future-service-v9"],
        ]
        for capabilities in missingCore + duplicates {
            let transport = DeviceLinkTestHTTP([(200, try discoveryPayload(capabilities, issuer: issuer))])
            let client = URLSessionNativeAuthClient(transport: transport, now: now)
            do {
                _ = try await client.capabilities(issuer: issuer)
                XCTFail("Discovery accepted missing core capabilities or a duplicate raw capability")
            } catch let error as NativeIdentityError {
                XCTAssertEqual(error, .invalidProtocol)
            }
        }
    }

    @MainActor
    func testHostedDeviceLinkRequiresPositiveNegotiationAndCurrentConsent() async throws {
        let examples: [([String], Int, String?)] = [
            (["chat-run-v1", "models-v1"], 1, nil),
            (["device-link-v2", "future-service-v9"], 1, nil),
            (["device-link-v1", "future-service-v9"], 1, "stream"),
            (["device-link-v1", "device-link-presence-v1"], 1, "stream-presence"),
            (["device-link-v1", "device-link-presence-v2"], 1, "stream"),
            (["device-link-presence-v1"], 1, nil),
            (["device-link-v1"], 2, nil),
        ]
        let consentCases: [Set<NativeHostedConsentScope>] = [[], [.deviceLink]]
        for (capabilities, version, streamAction) in examples {
            let advertised = streamAction != nil
            for scopes in consentCases {
                let grant = try makeGrant(scope: scopes)
                let payload = try JSONSerialization.data(withJSONObject: [
                    "serverVersion": "1.0.0", "protocolVersion": version,
                    "minClientProtocol": 1, "maxClientProtocol": 2, "capabilities": capabilities,
                ])
                let transport = DeviceLinkTestHTTP([(200, String(decoding: payload, as: UTF8.self))])
                let events = DeviceLinkNoHostedEvents()
                let hosted = NativeHostedSession(grant: grant,
                    client: URLSessionNativeHostedHandshakeClient(transport: transport), stream: events, now: now)
                defer { hosted.invalidate() }
                XCTAssertFalse(hosted.advertisesDeviceLink)
                XCTAssertFalse(hosted.canUseDeviceLinkRelay)
                XCTAssertNil(hosted.deviceLinkRelay(), "Stored consent cannot bypass capability negotiation")

                hosted.checkConnection(checkEvents: false)
                await hosted.waitForCurrentOperation()
                XCTAssertEqual(hosted.advertisesDeviceLink, advertised)
                let permitted = advertised && scopes.contains(.deviceLink)
                XCTAssertEqual(hosted.canUseDeviceLinkRelay, permitted)
                XCTAssertEqual(hosted.deviceLinkRelay()?.streamAction, permitted ? streamAction : nil)
                let requests = await transport.requests
                let eventCalls = await events.calls
                XCTAssertEqual(requests.count, 1)
                XCTAssertEqual(requests.first?.url, grant.session.issuer.endpoint("/api/native/v1/handshake"))
                XCTAssertEqual(eventCalls, 0)

                if permitted {
                    let expired = try NativeSession(issuer: grant.session.issuer, sessionId: grant.session.sessionId,
                        account: grant.session.account, expiresAt: now().addingTimeInterval(-1),
                        capabilities: NativeCapability.allCases, consentScopes: scopes)
                    hosted.update(NativeSessionGrant(session: expired, accessToken: grant.accessToken))
                    XCTAssertFalse(hosted.canUseDeviceLinkRelay)
                    XCTAssertNil(hosted.deviceLinkRelay(), "An advertised endpoint still requires unexpired consent")
                }
            }
        }
    }

    func testPresenceIsRequestedOnlyWhenAnnouncedAndARefusalOpensThePlainStreamAtOnce() async throws {
        let grant = try makeGrant(scope: [.deviceLink])
        /// Opens the stream twice, as after the minute the server allows, and returns what was asked and received.
        func open(announced: Bool, presenceStatus: Int) async throws
            -> (actions: [String], events: [NativeDeviceLinkEvent], rejected: Int, errors: [any Error]) {
            DeviceLinkStreamServer.reset(presenceStatus: presenceStatus)
            let seen = DeviceLinkStreamLog()
            let relay = NativeDeviceLinkRelay(grant: grant, authorize: {}, now: now, supportsPresence: announced,
                streamConfiguration: {
                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.protocolClasses = [DeviceLinkStreamServer.self]
                    return configuration
                }, sessionRejected: { await seen.reject() })
            var errors: [any Error] = []
            for _ in 1...2 {
                do { try await relay.receive { await seen.append($0) } } catch { errors.append(error) }
            }
            return (DeviceLinkStreamServer.actions, await seen.events, await seen.rejections, errors)
        }

        let plain = try await open(announced: false, presenceStatus: 400)
        XCTAssertEqual(plain.actions, ["stream", "stream"], "A server that announces nothing is never asked")
        XCTAssertEqual(plain.events, [.ready, .ready])

        for status in [400, 404] {
            let refused = try await open(announced: true, presenceStatus: status)
            XCTAssertEqual(refused.actions, ["stream-presence", "stream", "stream"], "Asked once, then plain at once")
            XCTAssertEqual(refused.events, [.ready, .ready])
            XCTAssertEqual(refused.rejected, 0)
            XCTAssertTrue(refused.errors.isEmpty, "The link must not notice the refusal: \(refused.errors)")
        }

        let answered = try await open(announced: true, presenceStatus: 200)
        XCTAssertEqual(answered.actions, ["stream-presence", "stream-presence"])

        // An ended sign-in or a busy server is not a refusal of presence.
        for status in [401, 409, 429, 503] {
            let other = try await open(announced: true, presenceStatus: status)
            XCTAssertEqual(other.actions, ["stream-presence", "stream-presence"])
            XCTAssertEqual(other.errors.count, 2)
            XCTAssertEqual(other.rejected, status == 401 ? 2 : 0)
        }
    }

    func testClosedFixtureCompareAndReplaceRejectsStaleData() throws {
        let storage = DeviceLinkTestSecretRecord()
        let first = Data("first".utf8), second = Data("second".utf8), stale = Data("stale".utf8)
        try storage.replace(first, expected: nil)
        try storage.replace(second, expected: first)
        XCTAssertThrowsError(try storage.replace(stale, expected: first))
        XCTAssertThrowsError(try storage.replace(stale, expected: nil))
        XCTAssertEqual(try storage.load(), second)
    }

    func testKeychainQueryUsesLoginKeychainWithoutSynchronizationOrAccessGroup() throws {
        let storage = KeychainNativeDeviceLinkSecretStorage()
        let query = try storage.query()
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "com.obsidian-raven.fusion.mac.dev.device-link")
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, "computer")
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, false)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertNil(query[kSecAttrAccessGroup as String])
        XCTAssertNil(query[kSecAttrAccessible as String])
        let context = try XCTUnwrap(query[kSecUseAuthenticationContext as String] as? LAContext)
        XCTAssertTrue(context.interactionNotAllowed)

        XCTAssertThrowsError(try KeychainNativeDeviceLinkSecretStorage(serviceName: "").query()) { error in
            XCTAssertEqual(error as? NativeDeviceLinkStorageError, .unavailable)
        }
        XCTAssertThrowsError(try storage.replace(Data(), expected: nil)) { error in
            XCTAssertEqual(error as? NativeDeviceLinkStorageError, .invalidRecord)
        }
        XCTAssertThrowsError(try storage.replace(Data(repeating: 0x5A, count: 2 * 1_024 * 1_024 + 1), expected: nil)) { error in
            XCTAssertEqual(error as? NativeDeviceLinkStorageError, .invalidRecord)
        }
    }

    private func readyDecoder(supportsPresence: Bool = false) throws -> NativeDeviceLinkSSEDecoder {
        var decoder = NativeDeviceLinkSSEDecoder(supportsPresence: supportsPresence)
        _ = try decoder.receive("event: ready")
        _ = try decoder.receive("data: {}")
        XCTAssertEqual(try decoder.receive(""), .ready)
        return decoder
    }

    private func discoveryPayload(_ capabilities: [String], issuer: NativeIssuer) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1, "issuer": issuer.rawValue, "supportedProtocolVersions": [1],
            "authentication": ["method": "browser-pkce-broker", "refreshSupported": true],
            "capabilities": capabilities,
        ])
        return String(decoding: data, as: UTF8.self)
    }

    private func makeGrant(scope: Set<NativeHostedConsentScope>) throws -> NativeSessionGrant {
        let issuer = try NativeIssuer("http://127.0.0.1:3410")
        let account = try NativeAccount(ownerId: "fixture-owner", displayName: "Fixture", email: "fixture@example.test")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
                                        expiresAt: Date(timeIntervalSince1970: 900), capabilities: NativeCapability.allCases,
                                        consentScopes: scope)
        return NativeSessionGrant(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
    }
}

private actor DeviceLinkTestHTTP: NativeHTTPTransport {
    private var responses: [(Int, String)]
    private(set) var requests: [URLRequest] = []
    init(_ responses: [(Int, String)]) { self.responses = responses }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        guard let url = request.url, !responses.isEmpty else { throw NativeDeviceLinkRelayError.invalidResponse }
        let (status, payload) = responses.removeFirst()
        return NativeHTTPResult(statusCode: status, url: url, mimeType: "application/json", data: Data(payload.utf8))
    }
}

private actor DeviceLinkNoHostedEvents: NativeHostedEventStreaming {
    private(set) var calls = 0
    func events(issuer: NativeIssuer, accessToken: NativeAccessToken,
                onEvent: @escaping @Sendable (NativeHostedEvent) async throws -> Void) async throws {
        calls += 1
        throw NativeHostedError.unavailable
    }
}

private final class DeviceLinkTestSecretRecord: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private var record: Data?
    private let lock = NSLock()
    func load() throws -> Data? { lock.withLock { record } }
    func save(_ data: Data) throws { lock.withLock { record = data } }
    func delete() throws { lock.withLock { record = nil } }
}

private actor DeviceLinkStreamLog {
    private(set) var events: [NativeDeviceLinkEvent] = []
    private(set) var rejections = 0
    func append(_ event: NativeDeviceLinkEvent) { events.append(event) }
    func reject() { rejections += 1 }
}

/// Answers the stream requests in this process. Nothing reaches a network.
private final class DeviceLinkStreamServer: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var status = 200
    nonisolated(unsafe) private static var asked: [String] = []
    static var actions: [String] { lock.withLock { asked } }
    static func reset(presenceStatus: Int) { lock.withLock { status = presenceStatus; asked = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let action = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "action" }?.value ?? ""
        let status = Self.lock.withLock { Self.asked.append(action); return action == "stream-presence" ? Self.status : 200 }
        let headers = status == 200 ? ["Content-Type": "text/event-stream", "Cache-Control": "no-store"]
            : ["Content-Type": "application/json"]
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((status == 200 ? "event: ready\ndata: {}\n\n" : "{}").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
