import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeAccountRavenClientTests: XCTestCase {
    func testSplitUTF8AndCRLFWithHeartbeat() throws {
        let run = UUID()
        var parser = NativeAccountRavenSSEParser(runID: run, after: 0)
        let wire = ": heartbeat\r\n\r\ndata: {\"type\":\"reply\",\"runId\":\"\(run)\",\"seq\":1,\"text\":\"Hello 🐦\"}\r\n\r\n"
        let events = try wire.utf8.compactMap { try parser.append($0) }
        XCTAssertEqual(events, [.init(runID: run, seq: 1, kind: .reply("Hello 🐦"))])
        try parser.finish()
    }

    func testReplayStartsAtRequestedCursorAndRejectsGapsDuplicatesForeignRuns() throws {
        let run = UUID()
        var parser = NativeAccountRavenSSEParser(runID: run, after: 5)
        XCTAssertEqual(try record(run: run, sequence: 6, parser: &parser)?.seq, 6)
        XCTAssertThrowsError(try record(run: run, sequence: 6, parser: &parser))
        var gap = NativeAccountRavenSSEParser(runID: run, after: 0)
        XCTAssertThrowsError(try record(run: run, sequence: 2, parser: &gap))
        var foreign = NativeAccountRavenSSEParser(runID: run, after: 0)
        XCTAssertThrowsError(try record(run: UUID(), sequence: 1, parser: &foreign))
    }

    func testMalformedUTF8TruncatedFramesAndOversizeAreRejected() throws {
        var invalid = NativeAccountRavenSSEParser(runID: UUID(), after: 0)
        XCTAssertNil(try invalid.append(0xff))
        XCTAssertThrowsError(try invalid.append(10))
        var truncated = NativeAccountRavenSSEParser(runID: UUID(), after: 0)
        for byte in "data: {".utf8 { _ = try truncated.append(byte) }
        XCTAssertThrowsError(try truncated.finish()) {
            XCTAssertEqual($0 as? NativeHostedStreamError, .interrupted)
        }
        var oversized = NativeAccountRavenSSEParser(runID: UUID(), after: 0)
        for _ in 0..<32_768 { _ = try oversized.append(65) }
        XCTAssertThrowsError(try oversized.append(65))
    }

    func testApprovalAndTerminalReasonsAreTypedAndBounded() throws {
        let run = UUID()
        var parser = NativeAccountRavenSSEParser(runID: run, after: 0)
        let approval = try record(run: run, sequence: 1, type: "approval",
            extra: ["approvalId": "a", "summary": "Read file", "deadline": 2_000_000_000_000], parser: &parser)
        XCTAssertEqual(approval?.kind, .approval(id: "a", summary: "Read file", deadline: Date(timeIntervalSince1970: 2_000_000_000)))
        XCTAssertEqual(try record(run: run, sequence: 2, type: "approvalResult",
            extra: ["approvalId": "a", "allow": false], parser: &parser)?.kind, .approvalResult(id: "a", allow: false))
        XCTAssertEqual(try record(run: run, sequence: 3, type: "finished",
            extra: ["reason": "stopped"], parser: &parser)?.kind, .finished(.stopped))
        var bad = NativeAccountRavenSSEParser(runID: run, after: 0)
        XCTAssertThrowsError(try record(run: run, sequence: 1, type: "reply",
            extra: ["text": String(repeating: "a", count: 4097)], parser: &bad))
    }

    func testCatalogMappingAndAuthoritativeDecision() async throws {
        let transport = FixtureTransport(body: "{\"agents\":[{\"id\":\"node\",\"name\":\"Raven\",\"status\":\"online\",\"models\":[{\"id\":\"model\",\"label\":\"Local model\",\"provider\":\"ollama\"}],\"defaultModelId\":\"model\"}]}")
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport)
        let agents = try await client.agents()
        XCTAssertEqual(agents.first?.models.first?.name, "Local model")
        XCTAssertEqual(agents.first?.defaultModelID, "model")
        await transport.respond(body: "{\"ok\":true,\"allow\":false}")
        let allow = try await client.decide(runID: UUID(), approvalID: "approval", allow: true)
        XCTAssertFalse(allow)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.url?.absoluteString, "https://fixture.example/api/native/v1/account-raven/agents")
        XCTAssertEqual(requests.first?.httpShouldHandleCookies, false)
    }

    func testTypedRefusalAndWrongOriginRejected() async throws {
        let transport = FixtureTransport(body: "{\"error\":{\"code\":\"start_expired\"}}", status: 409)
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport)
        do { _ = try await client.agents(); XCTFail("Expected refusal") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 409, code: "start_expired")) }
        await transport.respond(body: "{\"agents\":[]}", origin: URL(string: "https://other.example")!)
        do { _ = try await client.agents(); XCTFail("Expected origin refusal") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .invalidResponse) }
    }

    func testRevokedLeaseExpiryAndHTTPNeverSend() async throws {
        let transport = FixtureTransport(body: "{\"agents\":[]}")
        let lease = NativeMemoryVault.Lease()
        lease.revoke()
        let revoked = NativeAccountRavenClient(grant: try grant(), transport: transport,
            publication: .init(lease: lease, deadline: .distantFuture, now: { Date() }))
        do { _ = try await revoked.agents(); XCTFail("Expected revocation") } catch {}
        let expired = NativeAccountRavenClient(grant: try grant(expiry: .distantPast), transport: transport)
        do { _ = try await expired.agents(); XCTFail("Expected expiry") } catch {}
        let insecure = NativeAccountRavenClient(grant: try grant(issuer: "http://127.0.0.1:8123"), transport: transport)
        do { _ = try await insecure.agents(); XCTFail("Expected TLS refusal") }
        catch { XCTAssertEqual(error as? NativeIdentityError, .invalidIssuer) }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
    }

    private func grant(issuer: String = "https://fixture.example", expiry: Date = .distantFuture) throws -> NativeSessionGrant {
        let session = try NativeSession(issuer: NativeIssuer(issuer), sessionId: UUID(),
            account: NativeAccount(ownerId: "fixture", displayName: "Fixture", email: "fixture@example.test"),
            expiresAt: expiry, capabilities: NativeCapability.allCases)
        return NativeSessionGrant(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "F", count: 43)))
    }

    private actor FixtureTransport: NativeHTTPTransport {
        var requests: [URLRequest] = []
        var body: String
        var status: Int
        var origin: URL?
        init(body: String, status: Int = 200) { self.body = body; self.status = status }
        func respond(body: String, origin: URL? = nil) { self.body = body; self.status = 200; self.origin = origin }
        func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
            requests.append(request)
            return .init(statusCode: status, url: origin ?? request.url!, mimeType: "application/json", data: Data(body.utf8))
        }
    }

    private func record(run: UUID, sequence: Int, type: String = "started", extra: [String: Any] = [:],
                        parser: inout NativeAccountRavenSSEParser) throws -> NativeAccountRavenEvent? {
        var object = extra
        object["type"] = type; object["runId"] = run.uuidString; object["seq"] = sequence
        let json = try JSONSerialization.data(withJSONObject: object)
        let wire = Data("data: ".utf8) + json + Data("\n\n".utf8)
        var result: NativeAccountRavenEvent?
        for byte in wire { if let event = try parser.append(byte) { result = event } }
        return result
    }
}
