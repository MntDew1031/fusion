import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeDeviceLinkAttachmentTests: XCTestCase {
    private let link = String(repeating: "A", count: 32)
    private let challenge = String(repeating: "B", count: 32)
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 100) }

    func testAttachmentSignsExactSessionBoundTranscript() async throws {
        let grant = try grant()
        let identity = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
        let publicKey = NativeDeviceLinkCrypto.base64url(identity.publicKey.rawRepresentation)
        let http = AttachmentHTTP([
            (200, "{\"challengeId\":\"\(challenge)\",\"role\":\"desktop\",\"expiresAt\":150000,\"generation\":7}"),
            (200, "{\"attached\":true}"),
        ])
        let relay = NativeDeviceLinkRelay(grant: grant, transport: http, authorize: {}, now: now)
        try await relay.attach(linkID: link, identity: identity)
        let requests = await http.requests
        XCTAssertEqual(requests.count, 2)
        let request = try body(requests[0])
        XCTAssertEqual(request, ["action": "attachment-challenge", "linkId": link, "publicKey": publicKey])
        let completion = try body(requests[1])
        XCTAssertEqual(Set(completion.keys), ["action", "linkId", "challengeId", "signature"])
        XCTAssertEqual(completion["action"], "attachment-complete")
        XCTAssertEqual(completion["linkId"], link)
        XCTAssertEqual(completion["challengeId"], challenge)
        let signature = try NativeDeviceLinkCrypto.decodeBase64url(XCTUnwrap(completion["signature"]), expectedLength: 64)
        let transcript = "fusion-device-link-attachment-v1\nhttps://fusion.example\n" + relay.binding.accountBinding +
            "\n" + link + "\ndesktop\n12345678-9abc-4def-8123-123456789abc\n" + publicKey +
            "\n" + challenge + "\n150000\n7"
        XCTAssertTrue(identity.publicKey.isValidSignature(signature, for: Data(transcript.utf8)))
        for changed in [transcript + "\n", transcript.replacingOccurrences(of: "\ndesktop\n", with: "\nphone\n"),
                        transcript.replacingOccurrences(of: "\n150000\n7", with: "\n150000\n8"),
                        transcript.replacingOccurrences(of: "12345678-9abc-4def-8123-123456789abc", with: "22345678-9abc-4def-8123-123456789abc")] {
            XCTAssertFalse(identity.publicKey.isValidSignature(signature, for: Data(changed.utf8)))
        }
        XCTAssertTrue(requests.allSatisfy {
            $0.httpMethod == "POST" && $0.url == grant.session.issuer.endpoint("/api/native/v1/device-link") &&
                !$0.httpShouldHandleCookies
        })
        XCTAssertEqual(relay.binding.accountBinding, NativeDeviceLinkRelay.accountBinding(for: grant.session))
    }

    func testAlreadyAttachedDoesNotSendProofAndCompletionIsStrict() async throws {
        let identity = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
        let http = AttachmentHTTP([(200, "{\"attached\":true}")])
        try await NativeDeviceLinkRelay(grant: grant(), transport: http, authorize: {}, now: now)
            .attach(linkID: link, identity: identity)
        let requests = await http.requests
        XCTAssertEqual(requests.count, 1)

        for response in ["{\"attached\":false}", "{\"attached\":1}", "{\"attached\":true,\"extra\":true}", "{\"attached\":true,\"attached\":true}"] {
            let fixture = AttachmentHTTP([
                (200, "{\"challengeId\":\"\(challenge)\",\"role\":\"desktop\",\"expiresAt\":150000,\"generation\":0}"),
                (200, response),
            ])
            let relay = NativeDeviceLinkRelay(grant: try grant(), transport: fixture, authorize: {}, now: now)
            do { try await relay.attach(linkID: link, identity: identity); XCTFail("Malformed completion accepted") }
            catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .invalidResponse) }
        }
    }

    func testMalformedOrExpiredChallengeNeverSendsProof() async throws {
        let identity = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
        let valid = "{\"challengeId\":\"\(challenge)\",\"role\":\"desktop\",\"expiresAt\":150000,\"generation\":7}"
        let invalid = [
            valid.replacingOccurrences(of: "desktop", with: "phone"),
            valid.replacingOccurrences(of: challenge, with: challenge + "="),
            valid.replacingOccurrences(of: "150000", with: "100000"),
            valid.replacingOccurrences(of: "150000", with: "150000.5"),
            valid.replacingOccurrences(of: "150000", with: "true"),
            valid.replacingOccurrences(of: "150000", with: "9007199254740992"),
            valid.replacingOccurrences(of: "\"generation\":7", with: "\"generation\":-1"),
            valid.replacingOccurrences(of: "\"generation\":7", with: "\"generation\":true"),
            valid.replacingOccurrences(of: "\"generation\":7", with: "\"generation\":7.5"),
            valid.replacingOccurrences(of: "\"generation\":7", with: "\"generation\":7,\"generation\":8"),
            valid.replacingOccurrences(of: "}", with: ",\"extra\":0}"),
            "{\"attached\":1}", "{\"attached\":false}",
        ]
        for response in invalid {
            let http = AttachmentHTTP([(200, response)])
            let relay = NativeDeviceLinkRelay(grant: try grant(), transport: http, authorize: {}, now: now)
            do { try await relay.attach(linkID: link, identity: identity); XCTFail("Malformed challenge accepted") }
            catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .invalidResponse) }
            let requests = await http.requests
            XCTAssertEqual(requests.count, 1)
        }
    }

    func testUnsupportedAndUnspecifiedGoneRemainDistinctFromExplicitRevocation() async throws {
        let identity = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
        let cases: [(Int, String, NativeDeviceLinkRelayError.Code?)] = [
            (400, "{\"error\":{\"code\":\"invalid_device_link\"}}", .invalidLink),
            (404, "{}", nil), (410, "{}", nil),
            (410, "{\"error\":{\"code\":\"device_link_revoked\"}}", .revoked),
            (426, "{\"error\":{\"code\":\"unsupported_protocol\"}}", .protocolUnsupported),
        ]
        for (status, body, code) in cases {
            let relay = NativeDeviceLinkRelay(grant: try grant(), transport: AttachmentHTTP([(status, body)]),
                                              authorize: {}, now: now)
            do { try await relay.attach(linkID: link, identity: identity); XCTFail("HTTP rejection accepted") }
            catch let failure as NativeDeviceLinkRelayError { XCTAssertEqual(failure, .http(status: status, code: code)) }
        }
        XCTAssertNotEqual(NativeDeviceLinkRelayError.http(status: 410, code: nil).errorDescription,
                          NativeDeviceLinkRelayError.http(status: 410, code: .revoked).errorDescription)
    }

    private func body(_ request: URLRequest) throws -> [String: String] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
    }

    private func grant() throws -> NativeSessionGrant {
        let account = try NativeAccount(ownerId: "fixture-owner", displayName: "Fixture", email: "fixture@example.test")
        let session = try NativeSession(issuer: NativeIssuer("https://fusion.example"),
            sessionId: XCTUnwrap(UUID(uuidString: "12345678-9ABC-4DEF-8123-123456789ABC")), account: account,
            expiresAt: Date(timeIntervalSince1970: 900), capabilities: NativeCapability.allCases,
            consentScopes: [.deviceLink])
        return NativeSessionGrant(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
    }
}

private actor AttachmentHTTP: NativeHTTPTransport {
    private var replies: [(Int, String)]
    private(set) var requests: [URLRequest] = []
    init(_ replies: [(Int, String)]) { self.replies = replies }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        guard !replies.isEmpty, let url = request.url else { throw NativeDeviceLinkRelayError.invalidResponse }
        let (status, body) = replies.removeFirst()
        return NativeHTTPResult(statusCode: status, url: url, mimeType: "application/json", data: Data(body.utf8))
    }
}
