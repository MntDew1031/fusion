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
        let transport = FixtureTransport(body: "{\"agents\":[{\"id\":\"node\",\"name\":\"Raven\",\"status\":\"online\",\"models\":[{\"id\":\"model\",\"label\":\"Local model\",\"provider\":\"ollama\",\"locality\":\"local\"}],\"defaultModelId\":\"model\"}]}")
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport)
        let agents = try await client.agents()
        XCTAssertEqual(agents.first?.models.first?.name, "Local model")
        XCTAssertEqual(agents.first?.defaultModelID, "model")
        XCTAssertEqual(agents.first?.localityByModelID["model"], "local")
        await transport.respond(body: "{\"ok\":true,\"allow\":false}")
        let allow = try await client.decide(runID: UUID(), approvalID: "approval", allow: true)
        XCTAssertFalse(allow)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.url?.absoluteString, "https://fixture.example/api/native/v1/account-raven/agents")
        XCTAssertEqual(requests.first?.httpShouldHandleCookies, false)
    }

    func testThreadPagingAndClearUseGenerationAndDecodeMetadata() async throws {
        let chat = UUID(), run = UUID()
        let reply = String(repeating: "a", count: 128 * 1024)
        let page = """
        {"chatId":"\(chat)","generation":"g+1","messages":[{"sequence":2,"runId":"\(run)","createdAt":1766100000000,"role":"assistant","text":"\(reply)","model":{"id":"m","label":"Model","provider":"Anthropic","locality":"remote","nodeName":"Raven"}}],"headSequence":2,"hasOlder":true,"hasMore":false,"reset":false,"activeRunId":null}
        """
        let transport = FixtureTransport(body: page)
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport)
        let latest = try await client.thread(generation: nil, after: nil, before: nil)
        XCTAssertEqual(latest.chatId, chat)
        XCTAssertEqual(latest.messages.first?.model?.provider, "Anthropic")
        XCTAssertEqual(latest.messages.first?.text.count, reply.count)
        _ = try await client.thread(generation: "g+1", after: 2, before: nil)
        _ = try await client.thread(generation: "g+1", after: nil, before: 2)
        _ = try await client.clearThread(generation: "g+1")
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.url?.query), [nil, "generation=g%2B1&after=2", "generation=g%2B1&before=2", nil])
        XCTAssertEqual(requests.last?.httpMethod, "POST")
        let clearBody = try XCTUnwrap(requests.last?.httpBody)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: clearBody) as? [String: String])?["generation"], "g+1")
    }

    func testThreadRejectsBadPagesAndInvalidDirectionalRequests() async throws {
        let run = UUID(), chat = UUID()
        let transport = FixtureTransport(body: """
        {"chatId":"\(chat)","generation":"g","messages":[{"sequence":2,"runId":"\(run)","createdAt":1766100000000,"role":"user","text":"One"},{"sequence":2,"runId":"\(run)","createdAt":1766100000001,"role":"assistant","text":"Two"}],"headSequence":2,"hasOlder":false,"hasMore":false,"reset":false,"activeRunId":null}
        """)
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport)
        do { _ = try await client.thread(generation: nil, after: nil, before: nil); XCTFail("Expected invalid sequence") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .invalidResponse) }
        do { _ = try await client.thread(generation: nil, after: 1, before: nil); XCTFail("Expected generation") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .invalidResponse) }
        let requestCount = await transport.requests.count
        XCTAssertEqual(requestCount, 1)
    }

    func testTemporaryStatusesKeepRetryAfterAndCodedRefusals() async throws {
        let transport = FixtureTransport(body: "", status: 503, retryAfter: "3")
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport)
        do { _ = try await client.agents(); XCTFail("Expected temporary 503") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .temporary(status: 503, retryAfter: 3)) }
        await transport.respond(body: "busy", status: 429)
        do { _ = try await client.agents(); XCTFail("Expected temporary 429") }
        catch {
            XCTAssertEqual(error as? NativeAccountRavenError, .temporary(status: 429, retryAfter: nil))
            XCTAssertEqual(error.localizedDescription, "Fusion Cloud is busy. Try again in a moment.")
        }
        await transport.respond(body: "{\"error\":{\"code\":\"rate_limited\"}}", status: 429, retryAfter: "7")
        do { _ = try await client.agents(); XCTFail("Expected retryable coded 429") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .temporary(status: 429, retryAfter: 7)) }
        await transport.respond(body: "{\"error\":{\"code\":\"rate_limited\"}}", status: 429, retryAfter: "not-a-delay")
        do { _ = try await client.agents(); XCTFail("Expected retryable coded 429 without a usable delay") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .temporary(status: 429, retryAfter: nil)) }
        await transport.respond(body: "{\"error\":{\"code\":\"agent_offline\"}}", status: 503)
        do { _ = try await client.agents(); XCTFail("Expected coded refusal") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 503, code: "agent_offline")) }
        await transport.respond(body: "{\"error\":{\"code\":\"unexpected_gateway\"}}", status: 502)
        do { _ = try await client.agents(); XCTFail("Expected temporary unknown code") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .temporary(status: 502, retryAfter: nil)) }
    }

    func testCapacityAndAuthorityRefusalsStayTerminal() async throws {
        let transport = FixtureTransport(body: "{\"error\":{\"code\":\"too_many_sessions\"}}", status: 429,
                                         retryAfter: "60")
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport)
        do { _ = try await client.agents(); XCTFail("Expected terminal account capacity refusal") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 429, code: "too_many_sessions")) }
        await transport.respond(body: "{\"error\":{\"code\":\"session_revoked\"}}", status: 403)
        do { _ = try await client.agents(); XCTFail("Expected terminal revocation") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 403, code: "session_revoked")) }
        await transport.respond(body: "{\"error\":{\"code\":\"run_expired\"}}", status: 410)
        do { _ = try await client.agents(); XCTFail("Expected terminal run expiry") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 410, code: "run_expired")) }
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

    func testPrivacyDiscoveryAndExactPrivateStartBytes() async throws {
        let chat = UUID(), agentID = "fixture-agent", generation = UUID().uuidString.lowercased()
        let discovery = """
        {"protocol":"account-raven-privacy-v1","sessionScope":"fixture-scope","thread":{"chatId":"\(chat)","generation":"\(generation)","headSequence":12},"context":{"enabled":true,"revision":3},"agents":[{"id":"\(agentID)","name":"Fixture node","status":"online","models":[{"id":"model-a","label":"Synthetic A","provider":"Fixture A","locality":"remote","destinationId":"destination-a","routeRevision":"revision-a"}],"defaultModelId":"model-a"}]}
        """
        let transport = FixtureTransport(body: discovery)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PrivateStartCaptureProtocol.self]
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport,
            streamConfiguration: configuration, supportsPrivacy: true)
        XCTAssertTrue(client.supportsPrivacy)
        let review = try await client.privacy()
        XCTAssertEqual(review.thread.headSequence, 12)
        XCTAssertEqual(review.context.revision, 3)
        let requests = await transport.requests
        XCTAssertEqual(requests.first?.url?.path, "/api/native/v1/account-raven/privacy")
        let route = try XCTUnwrap(review.agents.first?.models.first)
        let legacy = NativeAccountRavenStart(agentID: agentID, runID: UUID(), chatID: chat,
            text: "CURRENT_PROMPT", modelID: route.id, sentAt: 1_800_000_000_000,
            threadGeneration: generation, shareLocalHistory: true)
        do { _ = try await client.start(legacy); XCTFail("Negotiated client must refuse legacy Start") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 409, code: "privacy_upgrade_required")) }
        for choices in [NativeAccountRavenPrivacyChoices(),
                        .init(syncedContext: true), .init(priorLocal: true),
                        .init(priorOtherProviders: true)] {
            let run = UUID()
            let start = NativeAccountRavenStart(agentID: agentID, runID: run, chatID: chat,
                text: "CURRENT_PROMPT", modelID: route.id, sentAt: 1_800_000_000_000,
                threadGeneration: generation, shareLocalHistory: true,
                privacyReview: .init(review: review, route: route, choices: choices))
            let stream = try await client.start(start)
            do { for try await _ in stream {} ; XCTFail("Expected fixture refusal") }
            catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 409, code: "route_changed")) }
            let capture = try XCTUnwrap(PrivateStartCaptureProtocol.take())
            let request = capture.request
            XCTAssertEqual(request.url?.path, "/api/native/v1/account-raven/private-start")
            XCTAssertEqual(request.httpMethod, "POST")
            let bytes = try XCTUnwrap(capture.body)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["agentId", "runId", "chatId", "threadGeneration", "text", "modelId", "sentAt", "review"])
            XCTAssertEqual(body["runId"] as? String, run.uuidString.lowercased())
            XCTAssertEqual(body["chatId"] as? String, chat.uuidString.lowercased())
            XCTAssertEqual(body["threadGeneration"] as? String, generation)
            XCTAssertEqual(body["text"] as? String, "CURRENT_PROMPT")
            let wireReview = try XCTUnwrap(body["review"] as? [String: Any])
            XCTAssertEqual(Set(wireReview.keys), ["sessionScope", "headSequence", "contextRevision", "destinationId", "routeRevision", "locality", "choices"])
            XCTAssertEqual(wireReview["sessionScope"] as? String, "fixture-scope")
            XCTAssertEqual(wireReview["headSequence"] as? Int, 12)
            XCTAssertEqual(wireReview["contextRevision"] as? Int, 3)
            XCTAssertEqual(wireReview["destinationId"] as? String, "destination-a")
            XCTAssertEqual(wireReview["routeRevision"] as? String, "revision-a")
            XCTAssertEqual(wireReview["locality"] as? String, "remote")
            XCTAssertEqual(wireReview["choices"] as? [String: Bool],
                ["syncedContext": choices.syncedContext, "priorLocal": choices.priorLocal,
                 "priorOtherProviders": choices.priorOtherProviders])
        }
    }

    func testPrivacyNegotiationUnavailableAndMalformedCatalogNeverStarts() async throws {
        let transport = FixtureTransport(body: "{}")
        let unavailable = NativeAccountRavenClient(grant: try grant(), transport: transport)
        XCTAssertFalse(unavailable.supportsPrivacy)
        do { _ = try await unavailable.privacy(); XCTFail("Expected upgrade refusal") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .server(status: 409, code: "privacy_upgrade_required")) }
        let before = await transport.requests
        XCTAssertTrue(before.isEmpty)
        let client = NativeAccountRavenClient(grant: try grant(), transport: transport, supportsPrivacy: true)
        do { _ = try await client.privacy(); XCTFail("Expected invalid discovery") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .invalidResponse) }
        await transport.respond(body: """
        {"protocol":"account-raven-privacy-v1","sessionScope":"scope","thread":{"chatId":"\(UUID())","generation":"g","headSequence":0},"context":{"enabled":true,"revision":1},"agents":[{"id":"node","name":"Node","status":"online","models":[{"id":"model","label":"Model","provider":"Provider","locality":"remote","destinationId":"d","routeRevision":"r"},{"id":"model","label":"Duplicate","provider":"Provider","locality":"remote","destinationId":"d","routeRevision":"r"}],"defaultModelId":"model"}]}
        """)
        do { _ = try await client.privacy(); XCTFail("Expected duplicate-route refusal") }
        catch { XCTAssertEqual(error as? NativeAccountRavenError, .invalidResponse) }
        let after = await transport.requests
        XCTAssertEqual(after.count, 2)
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
        var retryAfter: String?
        var origin: URL?
        init(body: String, status: Int = 200, retryAfter: String? = nil) {
            self.body = body; self.status = status; self.retryAfter = retryAfter
        }
        func respond(body: String, status: Int = 200, origin: URL? = nil, retryAfter: String? = nil) {
            self.body = body; self.status = status; self.origin = origin; self.retryAfter = retryAfter
        }
        func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
            requests.append(request)
            return .init(statusCode: status, url: origin ?? request.url!, mimeType: "application/json",
                         data: Data(body.utf8), retryAfter: retryAfter)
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

private final class PrivateStartCaptureProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var captured: (request: URLRequest, body: Data?)?

    static func take() -> (request: URLRequest, body: Data?)? {
        lock.lock(); defer { lock.unlock() }
        let request = captured
        captured = nil
        return request
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bytes = request.httpBody
        if bytes == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer[..<count])
            }
            bytes = data
        }
        Self.lock.lock()
        Self.captured = (request, bytes)
        Self.lock.unlock()
        let body = Data("{\"error\":{\"code\":\"route_changed\"}}".utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
