import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMacPeerWebFallbackClientTests: XCTestCase {
    private let linkID = String(repeating: "L", count: 32)
    private let eventID = "29a8e779-3208-4067-ad53-68b203b61631"
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 0) }

    func testEachActionUsesTheBoundIssuerAndOnlyItsContractFields() async throws {
        let grant = try makeGrant()
        let host = NativeDeviceLinkCrypto.base64url(Data(repeating: 1, count: 32))
        let guest = NativeDeviceLinkCrypto.base64url(Data(repeating: 2, count: 32))
        let pending = """
            {"linkId":"\(linkID)","state":"pending","expiresAt":"1970-01-01T00:05:00.000Z"}
            """
        let active = #"{"linkId":"\#(linkID)","state":"active"}"#
        let transport = FallbackTestTransport([
            (200, pending), (200, pending), (200, active), (202, #"{"id":"\#(eventID)"}"#),
            (200, #"{"events":[{"linkId":"\#(linkID)","id":"\#(eventID)","frame":"YQ"}]}"#),
            (200, #"{"acked":true}"#), (200, #"{"linkId":"\#(linkID)","state":"revoked"}"#)
        ])
        let installationID = UUID()
        let client = NativeMacPeerWebFallbackClient(grant: grant, installationID: installationID, advertised: true,
                                                   transport: transport, authorize: {}, now: now)
        let prepared = try await client.prepare(linkID: linkID, role: .host, ticket: host)
        let approved = try await client.approve(linkID: linkID, hostTicket: host, guestTicket: guest)
        let status = try await client.status(linkID: linkID)
        let enqueued = try await client.send(linkID: linkID, frame: "YQ")
        let received = try await client.receive(linkID: linkID, waitMilliseconds: 15_000)
        try await client.acknowledge(linkID: linkID, id: eventID)
        try await client.revoke(linkID: linkID)

        XCTAssertEqual(prepared, .pending(expiresAt: Date(timeIntervalSince1970: 300)))
        XCTAssertEqual(approved, prepared)
        XCTAssertEqual(status, .active)
        XCTAssertEqual(enqueued, eventID)
        XCTAssertEqual(received, [.init(id: eventID, linkID: linkID, frame: "YQ")])
        XCTAssertEqual(client.binding.sessionID, grant.session.sessionId)
        XCTAssertEqual(client.installationID, installationID)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 7)
        let bodies: [[String: Any]] = [
            ["action": "prepare", "role": "host", "ticket": host],
            ["action": "approve", "hostTicket": host, "guestTicket": guest],
            ["action": "status"], ["action": "send", "frame": "YQ"],
            ["action": "receive", "waitMs": 15_000], ["action": "ack", "id": eventID],
            ["action": "revoke"]
        ]
        for (request, body) in zip(requests, bodies) {
            XCTAssertEqual(request.url, grant.session.issuer.endpoint("/api/native/v1/device-link-fallback"))
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + grant.accessToken.rawValue)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Native-Protocol"), "1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Hosted-Protocol"), "1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let data = try XCTUnwrap(request.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var expected = body
            expected["linkId"] = linkID
            XCTAssertEqual(object as NSDictionary, expected as NSDictionary)
        }
    }

    func testUnavailableCapabilityMakesNoTrafficButPermitsAuthenticatedRevoke() async throws {
        let transport = FallbackTestTransport([(200, #"{"linkId":"\#(linkID)","state":"revoked"}"#)])
        let client = try client(transport, advertised: false)
        do {
            _ = try await client.status(linkID: linkID)
            XCTFail("A server without the feature got a status request.")
        } catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .transportUnavailable) }
        try await client.revoke(linkID: linkID)
        let bodies = await transport.requests
        XCTAssertEqual(bodies.count, 1)
    }

    func testSyntheticUnscopedExpiredAndSupersededAuthorityCannotReachWeb() async throws {
        let transport = FallbackTestTransport([])
        let grants = [
            try makeGrant(issuer: "https://mac-peer-fixture.example.test"),
            try makeGrant(scope: []),
            try makeGrant(expiresAt: Date(timeIntervalSince1970: -1))
        ]
        for grant in grants {
            let client = NativeMacPeerWebFallbackClient(grant: grant, installationID: UUID(), advertised: true,
                                                       transport: transport, authorize: {}, now: now)
            do { try await client.revoke(linkID: linkID); XCTFail("An invalid grant reached Web.") }
            catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .sessionUnavailable) }
        }
        let gated = try client(transport, authorize: { throw NativeDeviceLinkRelayError.sessionUnavailable })
        do { _ = try await gated.send(linkID: linkID, frame: "YQ"); XCTFail("A superseded grant reached Web.") }
        catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .sessionUnavailable) }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testTypedRefusalsNeverBecomeEnqueueReceipts() async throws {
        let statuses = [401, 403, 404, 409, 410, 429, 503]
        let transport = FallbackTestTransport(statuses.map { ($0, #"{"id":"\#(eventID)"}"#) })
        let rejected = FallbackRejectionLog()
        let client = NativeMacPeerWebFallbackClient(grant: try makeGrant(), installationID: UUID(), advertised: true,
                                                   transport: transport, authorize: {}, now: now,
                                                   sessionRejected: { await rejected.record() })
        for status in statuses {
            do { _ = try await client.send(linkID: linkID, frame: "YQ"); XCTFail("HTTP \(status) enqueued.") }
            catch let failure as NativeDeviceLinkRelayError {
                XCTAssertEqual(failure, .http(status: status, code: nil))
            }
        }
        let rejectedCount = await rejected.count
        XCTAssertEqual(rejectedCount, 1)
    }

    func testMalformedOrForeignRepliesNeverPassAsDelivery() async throws {
        let otherLink = String(repeating: "X", count: 32)
        let wrongLink = #"{"events":[{"linkId":"\#(otherLink)","id":"\#(eventID)","frame":"YQ"}]}"#
        let noncanonical = #"{"events":[{"linkId":"\#(linkID)","id":"\#(eventID)","frame":"YR"}]}"#
        let repeated = #"{"linkId":"\#(linkID)","id":"\#(eventID)","frame":"YQ"}"#
        let repeatedID = #"{"events":[\#(repeated),\#(repeated)]}"#
        let duplicateKey = #"{"id":"\#(eventID)","id":"\#(eventID)"}"#
        let responses = FallbackTestTransport([
            (200, wrongLink), (200, noncanonical), (200, repeatedID), (202, duplicateKey), (200, #"{"acked":1}"#)
        ])
        let client = try client(responses)
        for _ in 0..<3 {
            do {
                _ = try await client.receive(linkID: linkID, waitMilliseconds: 0)
                XCTFail("An invalid receive batch reached the endpoint.")
            } catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .invalidResponse) }
        }
        do { _ = try await client.send(linkID: linkID, frame: "YQ"); XCTFail("Duplicate receipt fields passed.") }
        catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .invalidResponse) }
        do { try await client.acknowledge(linkID: linkID, id: eventID); XCTFail("Numeric acknowledgement passed.") }
        catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .invalidResponse) }
    }

    private func client(_ transport: any NativeHTTPTransport, advertised: Bool = true,
                        authorize: @escaping @Sendable () throws -> Void = {}) throws -> NativeMacPeerWebFallbackClient {
        NativeMacPeerWebFallbackClient(grant: try makeGrant(), installationID: UUID(), advertised: advertised,
                                     transport: transport, authorize: authorize, now: now)
    }

    private func makeGrant(issuer: String = "http://127.0.0.1:3410",
                           scope: Set<NativeHostedConsentScope> = [.deviceLink],
                           expiresAt: Date = Date(timeIntervalSince1970: 900)) throws -> NativeSessionGrant {
        let account = try NativeAccount(ownerId: "fallback-test-owner", displayName: "Local Mac",
                                        email: "fallback-test@example.test")
        let session = try NativeSession(issuer: NativeIssuer(issuer), sessionId: UUID(), account: account,
                                        expiresAt: expiresAt, capabilities: NativeCapability.allCases,
                                        consentScopes: scope)
        return NativeSessionGrant(session: session,
                                  accessToken: try NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
    }
}

private actor FallbackTestTransport: NativeHTTPTransport {
    private var replies: [(Int, String)]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [(Int, String)]) { self.replies = replies }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        guard let endpoint = request.url, !replies.isEmpty else {
            throw NativeDeviceLinkRelayError.invalidResponse
        }
        let (status, reply) = replies.removeFirst()
        return NativeHTTPResult(statusCode: status, url: endpoint, mimeType: "application/json",
                                data: Data(reply.utf8))
    }
}

private actor FallbackRejectionLog {
    private(set) var count = 0
    func record() { count += 1 }
}
