import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatSyncSnapshotRetryTests: XCTestCase {
    func testBusyAndPreparingRetryTheSameSnapshotPage() async throws {
        let issuer = try NativeIssuer("https://sync.example.invalid")
        let account = try NativeAccount(ownerId: "retry-fixture", displayName: "Synthetic profile",
                                        email: "fixture@example.invalid", organizationId: nil)
        let session = try NativeSession(issuer: issuer, sessionId: UUID(), account: account,
            expiresAt: .now + 600, capabilities: NativeCapability.allCases, consentScopes: [.chatSync])
        let transport = PreparingSnapshotTransport()
        let client = NativeChatSyncClient(grant: .init(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "r", count: 43))),
            transport: transport, authorize: {}, now: { .now })

        let start = ContinuousClock.now
        let page = try await client.snapshot(pageToken: "fixture-page")
        let elapsed = start.duration(to: .now)
        XCTAssertNotNil(page.cursor)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.allSatisfy { $0.timeoutInterval == 25 })
        XCTAssertEqual(Set(requests.compactMap(\.url)), [try XCTUnwrap(requests.first?.url)])
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(requests.first?.url), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "pageToken" })?.value, "fixture-page")
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(4))
        XCTAssertLessThan(elapsed, .seconds(15))
    }
}

private actor PreparingSnapshotTransport: NativeHTTPTransport {
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        let url = try XCTUnwrap(request.url)
        switch requests.count {
        case 1, 2:
            let code = requests.count == 1 ? "snapshot_busy" : "snapshot_preparing"
            let fallback = requests.count == 1 ? 45 : 2
            let body = #"{"error":{"code":"\#(code)","retryAfter":\#(fallback)}}"#
            return NativeHTTPResult(statusCode: 503, url: url, mimeType: "application/json", data: Data(body.utf8),
                                    retryAfter: requests.count == 1 ? "0" : nil)
        default:
            let body = #"{"snapshotId":"0ed51827-5a40-4df9-8917-80a65f515323","capturedAt":1000,"expiresAt":10000,"entries":[],"hasMore":false,"cursor":"fixture:0"}"#
            return NativeHTTPResult(statusCode: 200, url: url, mimeType: "application/json", data: Data(body.utf8))
        }
    }
}
