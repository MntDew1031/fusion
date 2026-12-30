import CoreFoundation
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeMacPeerWebPauseClientTests: XCTestCase {
    private let linkID = String(repeating: "L", count: 32)
    private let eventID = "29a8e779-3208-4067-ad53-68b203b61631"
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 0) }

    func testAuthenticatedStatusAndSetUseOnlyThePauseContractFields() async throws {
        let view0 = #"{"local":{"paused":false,"revision":0},"peer":{"paused":false,"revision":0}}"#
        let view1 = #"{"local":{"paused":true,"revision":1},"peer":{"paused":false,"revision":0}}"#
        let view2 = #"{"local":{"paused":true,"revision":2},"peer":{"paused":false,"revision":0}}"#
        let transport = PauseTestTransport([
            (200, #"{"linkId":"\#(linkID)","state":"active","pause":\#(view0)}"#),
            (200, #"{"linkId":"\#(linkID)","state":"active","pause":\#(view1)}"#),
            (200, #"{"linkId":"\#(linkID)","state":"active","pause":\#(view2)}"#),
            (409, #"{"error":{"code":"mac_fallback_pause_conflict"},"pause":\#(view2)}"#),
            (503, #"{"error":{"code":"mac_fallback_peer_unavailable"},"pause":\#(view2)}"#)
        ])
        let grant = try makeGrant()
        let client = NativeMacPeerWebFallbackClient(grant: grant, installationID: UUID(), advertised: true,
            pauseAdvertised: true, transport: transport, authorize: {}, now: now)
        XCTAssertTrue(client.supportsPause)
        let first = try await client.pauseStatus(linkID: linkID)
        let applied = try await client.setPause(linkID: linkID, paused: true, expectedRevision: 0)
        let sameValue = try await client.setPause(linkID: linkID, paused: true, expectedRevision: 1)
        let conflict = try await client.setPause(linkID: linkID, paused: true, expectedRevision: 0)
        let unavailable = try await client.pauseStatus(linkID: linkID)
        let unpaused = NativeMacPeerWebPauseView(local: .init(paused: false, revision: 0),
                                                  peer: .init(paused: false, revision: 0))
        let paused = NativeMacPeerWebPauseView(local: .init(paused: true, revision: 1),
                                                peer: .init(paused: false, revision: 0))
        XCTAssertEqual(first, .active(unpaused))
        XCTAssertEqual(applied, .applied(paused))
        let pausedAgain = NativeMacPeerWebPauseView(local: .init(paused: true, revision: 2),
                                                     peer: .init(paused: false, revision: 0))
        XCTAssertEqual(sameValue, .applied(pausedAgain))
        XCTAssertEqual(conflict, .conflict(pausedAgain))
        XCTAssertEqual(unavailable, .peerUnavailable(pausedAgain))
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 5)
        for request in requests {
            XCTAssertEqual(request.url, grant.session.issuer.endpoint("/api/native/v1/device-link-fallback"))
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + grant.accessToken.rawValue)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Native-Protocol"), "1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Hosted-Protocol"), "1")
        }
        let bodies = try requests.map { try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.httpBody)) as? NSDictionary) }
        XCTAssertEqual(bodies[0], ["action": "status", "linkId": linkID, "includePause": true] as NSDictionary)
        XCTAssertEqual(bodies[1], ["action": "set_pause", "linkId": linkID, "paused": true,
                                 "expectedRevision": 0] as NSDictionary)
        XCTAssertEqual(bodies[2], ["action": "set_pause", "linkId": linkID, "paused": true,
                                 "expectedRevision": 1] as NSDictionary)
        XCTAssertEqual(bodies[3], bodies[1])
        XCTAssertEqual(bodies[4], bodies[0])
    }

    func testPausedTrafficIsNeverAnEnqueueOrDeliveryReceiptAndAckRemainsAvailable() async throws {
        let paused = #"{"error":{"code":"mac_fallback_paused"}}"#
        let transport = PauseTestTransport([(409, paused), (409, paused), (200, #"{"acked":true}"#)])
        let client = try makeClient(transport)
        do { _ = try await client.send(linkID: linkID, frame: "YQ"); XCTFail("Paused send enqueued") }
        catch let error as NativeMacPeerWebPauseError { XCTAssertEqual(error, .paused) }
        do { _ = try await client.receive(linkID: linkID, waitMilliseconds: 0); XCTFail("Paused receive delivered") }
        catch let error as NativeMacPeerWebPauseError { XCTAssertEqual(error, .paused) }
        try await client.acknowledge(linkID: linkID, id: eventID)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
    }

    func testStrictSnapshotsDoNotAcceptWrongScopeShapeOrNumbers() async throws {
        let other = String(repeating: "X", count: 32)
        let invalid = [
            #"{"linkId":"\#(other)","state":"active","pause":{"local":{"paused":false,"revision":0},"peer":{"paused":false,"revision":0}}}"#,
            #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":0,"revision":0},"peer":{"paused":false,"revision":0}}}"#,
            #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":false,"revision":-1},"peer":{"paused":false,"revision":0}}}"#,
            #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":false,"revision":0},"peer":{"paused":false,"revision":0},"role":"host"}}"#,
            #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":false,"revision":0},"peer":{"paused":false,"revision":0}},"extra":true}"#,
            #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":false,"revision":0},"peer":{"paused":false,"revision":0}},"pause":{}}"#
        ]
        let transport = PauseTestTransport(invalid.map { (200, $0) })
        let client = try makeClient(transport)
        for _ in invalid {
            do { _ = try await client.pauseStatus(linkID: linkID); XCTFail("Invalid pause view passed") }
            catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .invalidResponse) }
        }
    }

    func testOldStatusStaysStrictAndPauseRequiresAdvertisedCapability() async throws {
        let transport = PauseTestTransport([(200, #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":false,"revision":0},"peer":{"paused":false,"revision":0}}}"#)])
        let legacy = try makeClient(transport, pauseAdvertised: false)
        XCTAssertFalse(legacy.supportsPause)
        do { _ = try await legacy.pauseStatus(linkID: linkID); XCTFail("Pause was not advertised") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .transportUnavailable) }
        do { _ = try await legacy.setPause(linkID: linkID, paused: true, expectedRevision: 0); XCTFail("Pause was not advertised") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .transportUnavailable) }
        let old = try makeClient(transport, pauseAdvertised: true)
        do { _ = try await old.status(linkID: linkID); XCTFail("Legacy status accepted new fields") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .invalidResponse) }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testPendingStatusAndUnrelatedRefusalsKeepTheirExistingMeaning() async throws {
        let pending = #"{"linkId":"\#(linkID)","state":"pending","expiresAt":"1970-01-01T00:05:00.000Z"}"#
        let transport = PauseTestTransport([
            (200, pending),
            (409, #"{"error":{"code":"mac_fallback_pending"}}"#),
            (503, #"{"error":{"code":"backend_unavailable"}}"#)
        ])
        let client = try makeClient(transport)
        let status = try await client.pauseStatus(linkID: linkID)
        XCTAssertEqual(status, .pending(expiresAt: Date(timeIntervalSince1970: 300)))
        do { _ = try await client.setPause(linkID: linkID, paused: true, expectedRevision: 0); XCTFail("Pending pair changed") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .http(status: 409, code: nil)) }
        do { _ = try await client.pauseStatus(linkID: linkID); XCTFail("Backend outage became a pause snapshot") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .http(status: 503, code: .backendUnavailable)) }
    }

    func testPeerUnavailableSnapshotDoesNotClaimPauseWriteSuccess() async throws {
        let reply = #"{"error":{"code":"mac_fallback_peer_unavailable"},"pause":{"local":{"paused":true,"revision":1},"peer":{"paused":false,"revision":0}}}"#
        let client = try makeClient(PauseTestTransport([(503, reply)]))
        let result = try await client.setPause(linkID: linkID, paused: true, expectedRevision: 0)
        XCTAssertEqual(result, .peerUnavailable(.init(local: .init(paused: true, revision: 1),
                                                       peer: .init(paused: false, revision: 0))))
    }

    func testAcceptedWriteMustProveTheRequestedSideAndNextRevision() async throws {
        let bad = [
            #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":false,"revision":1},"peer":{"paused":false,"revision":0}}}"#,
            #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":true,"revision":0},"peer":{"paused":false,"revision":0}}}"#,
            #"{"linkId":"\#(linkID)","state":"active","pause":{"local":{"paused":true,"revision":2},"peer":{"paused":false,"revision":0}}}"#
        ]
        let transport = PauseTestTransport(bad.map { (200, $0) })
        let client = try makeClient(transport)
        for _ in bad {
            do { _ = try await client.setPause(linkID: linkID, paused: true, expectedRevision: 0); XCTFail("False write success") }
            catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .invalidResponse) }
        }
    }

    private func makeClient(_ transport: any NativeHTTPTransport, pauseAdvertised: Bool = true) throws -> NativeMacPeerWebFallbackClient {
        NativeMacPeerWebFallbackClient(grant: try makeGrant(), installationID: UUID(), advertised: true,
            pauseAdvertised: pauseAdvertised, transport: transport, authorize: {}, now: now)
    }

    private func makeGrant() throws -> NativeSessionGrant {
        let account = try NativeAccount(ownerId: "pause-test-owner", displayName: "Local Mac",
                                        email: "pause-test@example.test")
        let session = try NativeSession(issuer: NativeIssuer("http://127.0.0.1:3410"), sessionId: UUID(), account: account,
                                        expiresAt: Date(timeIntervalSince1970: 900), capabilities: NativeCapability.allCases,
                                        consentScopes: [.deviceLink])
        return NativeSessionGrant(session: session,
                                  accessToken: try NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
    }
}

private actor PauseTestTransport: NativeHTTPTransport {
    private var replies: [(Int, String)]
    private(set) var requests: [URLRequest] = []
    init(_ replies: [(Int, String)]) { self.replies = replies }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        guard let endpoint = request.url, !replies.isEmpty else { throw NativeDeviceLinkRelayError.invalidResponse }
        let (status, body) = replies.removeFirst()
        return NativeHTTPResult(statusCode: status, url: endpoint, mimeType: "application/json", data: Data(body.utf8))
    }
}
