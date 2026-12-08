import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeShareClientTests: XCTestCase {
    func testReviewedCreateListRevokeAndFixtureExpiry() async throws {
        let wire = try wireFixture()
        let review = try makeReview()
        let fixture = try client(replies: [
            .init(201, wire["createShareResponse"]!),
            .init(200, wire["listSharesResponse"]!),
            .init(204),
            .init(200, ["shares": [String]()])
        ])

        let created = try await fixture.client.create(review, expiration: .week, confirmation: NativeShareClient.createConfirmation)
        XCTAssertEqual(created.threadID, review.threadID)
        XCTAssertEqual(created.title, review.title)
        XCTAssertEqual(created.expiresAt.timeIntervalSince(created.createdAt), 7 * 86_400)
        XCTAssertEqual(created.viewerURL.absoluteString, "https://fusion.example/share/" + String(repeating: "a", count: 43))
        let listed = try await fixture.client.list()
        XCTAssertEqual(listed, [created])
        try await fixture.client.revoke(id: created.id)
        let remaining = try await fixture.client.list()
        XCTAssertTrue(remaining.isEmpty)

        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "DELETE", "GET"])
        for request in requests {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, "https://fusion.example/api/native/v1/shares")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Hosted-Protocol"), "1")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + fixture.token.rawValue)
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        }
        try assertBody(requests[0], equals: wire["createShareRequest"]!)
        try assertBody(requests[2], equals: wire["revokeShareRequest"]!)
    }

    func testEveryExpiryUsesItsWireValueAndWrongConfirmationSendsNothing() async throws {
        let wire = try wireFixture()
        let review = try makeReview()
        let expiryChoices = NativeShareExpiration.allCases
        let replies = try expiryChoices.map { _ in try ShareFixtureReply(201, wire["createShareResponse"]!) }
        let fixture = try client(replies: replies)
        await expect(.invalidRequest) {
            _ = try await fixture.client.create(review, expiration: .week, confirmation: "create share link")
        }
        for expiry in expiryChoices {
            _ = try await fixture.client.create(review, expiration: expiry, confirmation: NativeShareClient.createConfirmation)
        }
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.count, 4)
        let expirations = try requests.map {
            let data = try XCTUnwrap($0.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(object["expiration"] as? String)
        }
        XCTAssertEqual(expirations, ["hour", "day", "week", "month"])
    }

    func testManagementUnavailableKeepsNativeCatalogAndRevokeWithoutSendingUpdate() async throws {
        let wire = try wireFixture()
        let fixture = try client(replies: [.init(200, wire["listSharesResponse"]!), .init(204)])
        let links = try await fixture.client.listAccount()
        let link = try XCTUnwrap(links.first)
        XCTAssertFalse(fixture.client.supportsManagement)
        XCTAssertEqual(link.source, .native)
        let review = try makeReview()
        await expect(.updateRequired) {
            _ = try await fixture.client.update(link, review: review, expiration: .month,
                                                confirmation: NativeShareClient.updateConfirmation)
        }
        try await fixture.client.revoke(link)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "DELETE"])
        XCTAssertTrue(requests.allSatisfy { $0.url?.path == "/api/native/v1/shares" })
        try assertBody(requests[1], equals: wire["revokeShareRequest"]!)
    }

    func testManagedAccountCatalogAndRevokeUseNativeBearerRoute() async throws {
        let wire = try wireFixture()
        var row = try XCTUnwrap((wire["listSharesResponse"] as? [String: [[String: Any]]])?["shares"]?.first)
        row["source"] = "web"
        row["threadId"] = "hosted-thread-non-uuid"
        let fixture = try client(replies: [.init(200, ["shares": [row]]), .init(204)], management: true)
        let links = try await fixture.client.listAccount()
        let link = try XCTUnwrap(links.first)
        XCTAssertEqual(link.source, .web)
        XCTAssertEqual(link.threadID, "hosted-thread-non-uuid")
        XCTAssertEqual(link.viewerURL.host, "fusion.example")
        try await fixture.client.revoke(link)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "DELETE"])
        XCTAssertTrue(requests.allSatisfy { $0.url?.path == "/api/native/v1/shares/account" && !$0.httpShouldHandleCookies })
        try assertBody(requests[1], equals: ["id": link.id.uuidString.lowercased(), "source": "web"])
    }

    func testReviewedNativeUpdatePreservesIdentityAndURLAndRejectsUnreviewedTarget() async throws {
        let wire = try wireFixture()
        var row = try XCTUnwrap((wire["listSharesResponse"] as? [String: [[String: Any]]])?["shares"]?.first)
        row["source"] = "native"
        var updated = row
        updated["updatedAt"] = "2026-11-20T12:00:00.000Z"
        updated["expiresAt"] = "2026-12-20T12:00:00.000Z"
        let fixture = try client(replies: [.init(200, ["shares": [row]]), .init(200, ["share": updated])], management: true)
        let links = try await fixture.client.listAccount()
        let link = try XCTUnwrap(links.first)
        let review = try makeReview()
        await expect(.invalidRequest) {
            _ = try await fixture.client.update(link, review: review, expiration: .month, confirmation: "")
        }
        let result = try await fixture.client.update(link, review: review, expiration: .month,
                                                     confirmation: NativeShareClient.updateConfirmation)
        XCTAssertEqual(result.id, link.id)
        XCTAssertEqual(result.viewerURL, link.viewerURL)
        XCTAssertGreaterThan(result.expiresAt, link.expiresAt)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PUT"])
        var expected = try XCTUnwrap(wire["createShareRequest"] as? [String: Any])
        expected["id"] = link.id.uuidString.lowercased()
        expected["expiration"] = "month"
        expected["confirmation"] = NativeShareClient.updateConfirmation
        try assertBody(requests[1], equals: expected)
    }

    func testManagementRejectsForeignSourcesChangedURLAndRevokedGrant() async throws {
        let wire = try wireFixture()
        var row = try XCTUnwrap((wire["listSharesResponse"] as? [String: [[String: Any]]])?["shares"]?.first)
        row["source"] = "unknown"
        let unknown = try client(replies: [.init(200, ["shares": [row]])], management: true)
        await expect(.invalidResponse) { _ = try await unknown.client.listAccount() }
        row["source"] = "native"
        var changed = row
        changed["viewerPath"] = "/share/" + String(repeating: "b", count: 43)
        let fixture = try client(replies: [.init(200, ["shares": [row]]), .init(200, ["share": changed])], management: true)
        let links = try await fixture.client.listAccount()
        let link = try XCTUnwrap(links.first)
        await expect(.invalidResponse) {
            _ = try await fixture.client.update(link, review: self.makeReview(), expiration: .week,
                                                confirmation: NativeShareClient.updateConfirmation)
        }
        let lease = NativeMemoryVault.Lease()
        let revoked = try client(replies: [.init(200, ["shares": [row]])], management: true,
                                 authorize: { try lease.active {} }, onRequest: { lease.revoke() })
        do {
            _ = try await revoked.client.listAccount()
            XCTFail("Revoked account catalog returned")
        } catch NativeMemoryVault.Failure.unavailable {}
    }

    func testAccountMutationsRejectOtherOwnerWebSnapshotAndWrongThreadBeforeSending() async throws {
        let wire = try wireFixture()
        var row = try XCTUnwrap((wire["listSharesResponse"] as? [String: [[String: Any]]])?["shares"]?.first)
        row["source"] = "native"
        let fixture = try client(replies: [.init(200, ["shares": [row]])], management: true)
        let links = try await fixture.client.listAccount()
        let link = try XCTUnwrap(links.first)
        let otherOwner = try client(replies: [], management: true, ownerID: "other-owner")
        await expect(.invalidRequest) { try await otherOwner.client.revoke(link) }
        await expect(.invalidRequest) {
            _ = try await otherOwner.client.update(link, review: self.makeReview(), expiration: .week,
                                                   confirmation: NativeShareClient.updateConfirmation)
        }
        let noManagement = try client(replies: [])
        row["source"] = "web"
        let web = try client(replies: [.init(200, ["shares": [row]])], management: true)
        let webLinks = try await web.client.listAccount()
        let webLink = try XCTUnwrap(webLinks.first)
        await expect(.updateRequired) { try await noManagement.client.revoke(webLink) }
        await expect(.invalidRequest) {
            _ = try await web.client.update(webLink, review: self.makeReview(), expiration: .week,
                                            confirmation: NativeShareClient.updateConfirmation)
        }
        row["source"] = "native"
        row["threadId"] = UUID().uuidString.lowercased()
        let wrongThread = try client(replies: [.init(200, ["shares": [row]])], management: true)
        let wrongLinks = try await wrongThread.client.listAccount()
        let wrongLink = try XCTUnwrap(wrongLinks.first)
        await expect(.invalidRequest) {
            _ = try await wrongThread.client.update(wrongLink, review: self.makeReview(), expiration: .week,
                                                    confirmation: NativeShareClient.updateConfirmation)
        }
        let otherRequests = await otherOwner.transport.requests
        let disabledRequests = await noManagement.transport.requests
        let webRequests = await web.transport.requests
        let wrongRequests = await wrongThread.transport.requests
        XCTAssertTrue(otherRequests.isEmpty)
        XCTAssertTrue(disabledRequests.isEmpty)
        XCTAssertEqual(webRequests.count, 1)
        XCTAssertEqual(wrongRequests.count, 1)
    }

    func testManagementMissingEndpointAndMissingTargetRemainDistinct() async throws {
        let wire = try wireFixture()
        var row = try XCTUnwrap((wire["listSharesResponse"] as? [String: [[String: Any]]])?["shares"]?.first)
        row["source"] = "native"
        let fixture = try client(replies: [
            .init(404, mimeType: "text/html"), .init(200, ["shares": [row]]),
            .init(404, ["error": ["code": "share_not_found"]]), .init(405),
            .init(404, ["error": ["code": "share_not_found"]])
        ], management: true)
        await expect(.updateRequired) { _ = try await fixture.client.listAccount() }
        let links = try await fixture.client.listAccount()
        let link = try XCTUnwrap(links.first)
        await expect(.shareMissing) { try await fixture.client.revoke(link) }
        await expect(.updateRequired) {
            _ = try await fixture.client.update(link, review: self.makeReview(), expiration: .week,
                                                confirmation: NativeShareClient.updateConfirmation)
        }
        await expect(.shareMissing) {
            _ = try await fixture.client.update(link, review: self.makeReview(), expiration: .week,
                                                confirmation: NativeShareClient.updateConfirmation)
        }
    }

    func testHostedCitationStatusRetentionAndBothCleanupWires() async throws {
        let wire = try wireFixture()
        var empty = try XCTUnwrap(wire["storageChangeResponse"] as? [String: Any])
        var emptyStorage = try XCTUnwrap(empty["storage"] as? [String: Any])
        for key in ["recordCount", "sourceCount", "usedBytes"] { emptyStorage[key] = 0 }
        emptyStorage["oldestAt"] = NSNull()
        emptyStorage["newestAt"] = NSNull()
        empty["storage"] = emptyStorage
        let fixture = try client(replies: [
            .init(200, wire["storageResponse"]!),
            .init(200, wire["storageChangeResponse"]!),
            .init(200, wire["storageChangeResponse"]!),
            .init(200, empty)
        ])
        let status = try await fixture.client.citationStorage()
        XCTAssertEqual(status.retentionDays, 30)
        XCTAssertEqual(status.allowedRetentionDays, [7, 30, 90])
        XCTAssertEqual(status.recordCount, 2)
        XCTAssertEqual(status.sourceCount, 3)
        XCTAssertEqual(status.maxRecords, 500)
        XCTAssertEqual(status.maxBytes, 67_108_864)
        await expect(.invalidRequest) { _ = try await fixture.client.setCitationRetention(1) }
        let retention = try await fixture.client.setCitationRetention(7)
        XCTAssertEqual(retention.storage.retentionDays, 7)
        let expired = try await fixture.client.deleteExpiredCitations()
        XCTAssertEqual(expired.removedRecords, 1)
        XCTAssertEqual(expired.removedBytes, 800)
        await expect(.invalidRequest) { _ = try await fixture.client.deleteAllCitations(confirmation: "delete all") }
        let deleted = try await fixture.client.deleteAllCitations(confirmation: NativeShareClient.deleteCitationConfirmation)
        XCTAssertEqual(deleted.storage.recordCount, 0)
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PATCH", "DELETE", "DELETE"])
        XCTAssertTrue(requests.allSatisfy { $0.url?.absoluteString == "https://fusion.example/api/native/v1/citations/storage" })
        try assertBody(requests[1], equals: wire["retentionRequest"]!)
        try assertBody(requests[2], equals: wire["cleanupExpiredRequest"]!)
        try assertBody(requests[3], equals: wire["cleanupAllRequest"]!)
    }

    func testReviewRedactsFullQuotedValuesAndBasicCredentialsBeforeCreatingWireBody() async throws {
        let wire = try wireFixture()
        let fixture = try client(replies: [.init(201, wire["createShareResponse"]!)])
        let review = try makeReview(messages: [
            ("user", #"clientSecret="fresh \"pearl\" suffix" Basic Ymx1ZS1za2llcw=="#),
            ("assistant", "[File: cite_1234567890123456/file_12345678|household note]"),
            ("user", "øpassword=\u{FEFF}\"discard these words\""),
            ("system", "Private system instructions"),
            ("assistant", "")
        ])
        XCTAssertEqual(review.messages.map(\.text), ["clientSecret=[redacted] Basic [redacted]", "[private citation omitted]", "øpassword=[redacted]"])
        _ = try await fixture.client.create(review, expiration: .week, confirmation: NativeShareClient.createConfirmation)
        let requests = await fixture.transport.requests
        let request = try XCTUnwrap(requests.first)
        let data = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["confirmation", "threadId", "title", "messages", "expiration"])
        let messages = try XCTUnwrap(object["messages"] as? [[String: String]])
        XCTAssertEqual(messages, review.messages.map { ["role": $0.role.rawValue, "text": $0.text] })
        XCTAssertThrowsError(try makeReview(messages: [("system", "Local instructions"), ("assistant", "")]))
    }

    func testMissingConsentOtherScopeExpiryAndIssuerRefuseBeforeRequest() async throws {
        let noConsent = try client(replies: [], scope: nil)
        let vault = try client(replies: [], scope: .vaultSync)
        let expired = try client(replies: [], expiresAt: .distantPast)
        let otherIssuer = try client(replies: [], issuerMatches: false)
        let noCapability = try client(replies: [], hasCapability: false)
        for (fixture, error) in [(noConsent, NativeShareError.consentRequired), (vault, .consentRequired),
                                 (expired, .consentRequired), (otherIssuer, .updateRequired), (noCapability, .serviceDisabled)] {
            await expect(error) { _ = try await fixture.client.list() }
            let requests = await fixture.transport.requests
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testOwnerGrantRevocationRejectsInFlightResultAndFurtherRequests() async throws {
        let lease = NativeMemoryVault.Lease()
        let fixture = try client(replies: [.init(200, ["shares": [String]()])], authorize: {
            try lease.active {}
        }, onRequest: {
            lease.revoke()
        })
        for _ in 0..<2 {
            do {
                _ = try await fixture.client.list()
                XCTFail("Revoked grant accepted a reply")
            } catch NativeMemoryVault.Failure.unavailable {}
        }
        let requests = await fixture.transport.requests
        XCTAssertEqual(requests.count, 1)
    }

    func testDisabledMissingAndConflictAreDistinctWithoutRemoteMessageText() async throws {
        let wire = try wireFixture()
        let fixture = try client(replies: [
            .init(404, wire["disabledResponse"]!),
            .init(404, ["error": ["code": "share_not_found", "message": "private failure"]]),
            .init(409, wire["conflictResponse"]!),
            .init(404, mimeType: "text/html")
        ])
        let review = try makeReview()
        await expect(.serviceDisabled) { _ = try await fixture.client.list() }
        await expect(.shareMissing) { try await fixture.client.revoke(id: UUID()) }
        await expect(.conflict) {
            _ = try await fixture.client.create(review, expiration: .week, confirmation: NativeShareClient.createConfirmation)
        }
        await expect(.serviceDisabled) { _ = try await fixture.client.citationStorage() }
    }

    func testInvalidLinkPathsAndResponseOriginFailClosed() async throws {
        let wire = try wireFixture()
        let envelope = try XCTUnwrap(wire["listSharesResponse"] as? [String: [[String: Any]]])
        let valid = try XCTUnwrap(envelope["shares"]?.first)
        for path in ["//untrusted.example/share/" + String(repeating: "a", count: 43),
                     "/share/" + String(repeating: "a", count: 42) + "/",
                     "/share/" + String(repeating: "a", count: 43) + "?escape=true"] {
            var row = valid
            row["viewerPath"] = path
            let fixture = try client(replies: [.init(200, ["shares": [row]])])
            await expect(.invalidResponse) { _ = try await fixture.client.list() }
        }
        let external = try XCTUnwrap(URL(string: "https://elsewhere.example/api/native/v1/shares"))
        let redirected = try client(replies: [.init(200, envelope, url: external)])
        await expect(.invalidResponse) { _ = try await redirected.client.list() }
    }

    func testInvalidCitationCountsAreRefused() async throws {
        let wire = try wireFixture()
        var envelope = try XCTUnwrap(wire["storageResponse"] as? [String: [String: Any]])
        envelope["storage"]?["usedBytes"] = -1
        let fixture = try client(replies: [.init(200, envelope)])
        await expect(.invalidResponse) { _ = try await fixture.client.citationStorage() }
    }

    private func makeReview(messages: [(String, String)] = [
        ("user", "Suggest three herbs for a sunny windowsill."),
        ("assistant", "Try basil, thyme, and rosemary.")
    ]) throws -> NativeShareReview {
        let object: [String: Any] = ["schema": "fusion.conversation", "version": 1,
            "threadId": "11111111-1111-4111-8111-111111111111", "title": "A fictional garden plan",
            "sourceUpdatedAt": "2026-11-19T12:00:00.000Z", "exportedAt": "2026-11-19T12:00:00.000Z",
            "messages": messages.map { message -> [String: Any] in
                ["id": UUID().uuidString, "role": message.0, "text": message.1,
                 "omittedToolActivity": 0, "attachments": [String]()]
            }]
        let archive = try NativeChatPortableConversation.parse(JSONSerialization.data(withJSONObject: object))
        return try NativeShareReview(archive: archive)
    }

    private func wireFixture() throws -> [String: Any] {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let data = try Data(contentsOf: root.appendingPathComponent("tests/fixtures/share-v1.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func assertBody(_ request: URLRequest, equals fixture: Any) throws {
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? NSDictionary)
        XCTAssertTrue(object.isEqual(fixture))
    }

    private func expect(_ expected: NativeShareError, operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)")
        } catch let error as NativeShareError {
            XCTAssertEqual(error, expected)
        } catch {
            XCTFail("Unexpected error type")
        }
    }

    private func client(replies: [ShareFixtureReply], scope: NativeHostedConsentScope? = .share,
                        expiresAt: Date = .distantFuture, issuerMatches: Bool = true, hasCapability: Bool = true, management: Bool = false, ownerID: String = "test-owner",
                        authorize: @escaping @Sendable () throws -> Void = {},
                        onRequest: @escaping @Sendable () -> Void = {})
        throws -> (client: NativeShareClient, transport: ShareFixtureTransport, token: NativeAccessToken) {
        let issuer = try NativeIssuer("https://fusion.example")
        let token = try NativeAccessToken("fna1_" + String(repeating: "A", count: 43))
        let account = try NativeAccount(ownerId: ownerID, displayName: "Fixture", email: "fixture@example.com")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
                                        expiresAt: expiresAt, capabilities: NativeCapability.allCases, consentScope: scope)
        let handshake = try NativeHostedHandshake.decode(JSONSerialization.data(withJSONObject: [
            "serverVersion": "0.19.13", "protocolVersion": 1, "minClientProtocol": 1, "maxClientProtocol": 1,
            "capabilities": hasCapability ? ["share-v1"] + (management ? ["share-management-v1"] : []) : []
        ]))
        let transport = ShareFixtureTransport(replies: replies, onRequest: onRequest)
        let value = NativeShareClient(grant: NativeSessionGrant(session: session, accessToken: token), handshake: handshake,
            handshakeIssuer: issuerMatches ? issuer : try NativeIssuer("https://elsewhere.example"), transport: transport,
            authorize: authorize)
        return (value, transport, token)
    }
}

private struct ShareFixtureReply: Sendable {
    let status: Int
    let data: Data
    let url: URL?
    let mimeType: String?

    init(_ status: Int, _ object: Any? = nil, url: URL? = nil, mimeType: String? = "application/json") throws {
        self.status = status
        self.url = url
        self.mimeType = mimeType
        self.data = try object.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
    }
}

private actor ShareFixtureTransport: NativeHTTPTransport {
    private var replies: [ShareFixtureReply]
    private let onRequest: @Sendable () -> Void
    private(set) var requests: [URLRequest] = []

    init(replies: [ShareFixtureReply], onRequest: @escaping @Sendable () -> Void) {
        self.replies = replies
        self.onRequest = onRequest
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        onRequest()
        guard !replies.isEmpty, let requestURL = request.url else { throw NativeShareError.unavailable }
        let reply = replies.removeFirst()
        return NativeHTTPResult(statusCode: reply.status, url: reply.url ?? requestURL, mimeType: reply.mimeType, data: reply.data)
    }
}
