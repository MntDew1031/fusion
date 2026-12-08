import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeHostedEventStreamTests: XCTestCase {
    private let responseID = "123e4567-e89b-42d3-a456-426614174000"

    func testProtocolFixtureDecodesEveryKnownEventAndSkipsUnsupported() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../tests/fixtures/hosted-protocol-v1.json").standardizedFileURL
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        let records = try XCTUnwrap(root["events"] as? [[String: Any]])
        XCTAssertEqual(records.count, NativeHostedTypedStreamDecoder.Kind.allCases.count)
        var seen: [NativeHostedTypedStreamDecoder.Kind] = []
        for record in records {
            var example = record
            example["id"] = "\(responseID):1"
            example["seq"] = 1
            var decoder = NativeHostedTypedStreamDecoder()
            let wire = try JSONSerialization.data(withJSONObject: example)
            XCTAssertNil(try decoder.receive(line: "data: " + String(decoding: wire, as: UTF8.self)))
            if let event = try decoder.receive(line: "") {
                seen.append(event.type)
                XCTAssertEqual(event.id, "\(responseID):1")
                XCTAssertNotNil(try JSONSerialization.jsonObject(with: event.payloadJSON) as? [String: Any])
            }
        }
        XCTAssertEqual(Set(seen), Set(NativeHostedTypedStreamDecoder.Kind.allCases).subtracting([.unsupported]))
    }

    func testUnknownFieldsAndTypesAdvanceSequenceWithoutDelivery() throws {
        var decoder = NativeHostedTypedStreamDecoder()
        XCTAssertNil(try record(&decoder, type: "future-event", seq: 1, payload: ["new": true], extra: ["later": 42]))
        XCTAssertNil(try record(&decoder, type: "unsupported", seq: 2, payload: ["originalType": "future-event"]))
        let finish = try XCTUnwrap(record(&decoder, type: "finish", seq: 3, payload: ["future": ["ok": true]]))
        XCTAssertEqual(finish.type, .finish)
        XCTAssertEqual(try decoder.close(), .finish)
    }

    func testMissingTerminalAndMalformedSequenceFailClosed() throws {
        var decoder = NativeHostedTypedStreamDecoder()
        _ = try record(&decoder, type: "ready", seq: 1, payload: [:])
        XCTAssertThrowsError(try decoder.close()) { XCTAssertEqual($0 as? NativeHostedStreamError, .interrupted) }
        XCTAssertThrowsError(try record(&decoder, type: "finish", seq: 3, payload: [:])) {
            XCTAssertEqual($0 as? NativeHostedStreamError, .invalidEvent)
        }
        var aborted = NativeHostedTypedStreamDecoder()
        _ = try record(&aborted, type: "abort", seq: 1, payload: [:])
        XCTAssertEqual(try aborted.close(), .abort)
        var failed = NativeHostedTypedStreamDecoder()
        _ = try record(&failed, type: "error", seq: 1, payload: ["errorText": "failure"])
        XCTAssertEqual(try failed.close(), .error)
    }

    func testHostedEventsUseOnlyNativeEndpointAndRequireFinish() async throws {
        let issuer = try NativeIssuer("https://fusion.example")
        let token = try NativeAccessToken("fna1_" + String(repeating: "a", count: 43))
        let requestLog = HostedRequestLog()
        HostedSSEURLProtocol.reply = { request in
            await requestLog.record(request)
            return (200, self.sse(["ready", "finish"]))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HostedSSEURLProtocol.self]
        let client = URLSessionNativeHostedEventClient(configuration: configuration)
        let events = HostedReceivedEvents()
        try await client.events(issuer: issuer, accessToken: token) { event in await events.append(event) }
        let received = await events.values
        XCTAssertEqual(received, [.ready, .finish])
        let captured = await requestLog.value
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.url?.path, "/api/native/v1/events")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Fusion-Hosted-Protocol"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + token.rawValue)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        HostedSSEURLProtocol.reply = { _ in (200, self.sse(["ready"])) }
        do { try await client.events(issuer: issuer, accessToken: token) { _ in }; XCTFail("Accepted incomplete stream") }
        catch { XCTAssertEqual(error as? NativeHostedStreamError, .interrupted) }
        HostedSSEURLProtocol.reply = { _ in (426, Data("untrusted server text".utf8)) }
        do { try await client.events(issuer: issuer, accessToken: token) { _ in }; XCTFail("Accepted unsupported protocol") }
        catch { XCTAssertEqual(error as? NativeHostedError, .updateRequired); XCTAssertFalse(error.localizedDescription.contains("untrusted")) }
    }

    private func record(_ decoder: inout NativeHostedTypedStreamDecoder, type: String, seq: Int,
                        payload: [String: Any], extra: [String: Any] = [:]) throws -> NativeHostedTypedStreamDecoder.Event? {
        var object: [String: Any] = ["protocol": 1, "type": type, "id": "\(responseID):\(seq)", "seq": seq, "payload": payload]
        object.merge(extra) { old, _ in old }
        let data = try JSONSerialization.data(withJSONObject: object)
        _ = try decoder.receive(line: "data: " + String(decoding: data, as: UTF8.self))
        return try decoder.receive(line: "")
    }

    private func sse(_ types: [String]) -> Data {
        let text = types.enumerated().map { index, type in
            "data: {\"protocol\":1,\"type\":\"\(type)\",\"id\":\"\(responseID):\(index + 1)\",\"seq\":\(index + 1),\"payload\":{}}\n\n"
        }.joined()
        return Data(text.utf8)
    }
}

private actor HostedRequestLog {
    private(set) var value: URLRequest?
    func record(_ request: URLRequest) { value = request }
}

private actor HostedReceivedEvents {
    private(set) var values: [NativeHostedEvent] = []
    func append(_ event: NativeHostedEvent) { values.append(event) }
}

private final class HostedSSEURLProtocol: URLProtocol {
    static var reply: (@Sendable (URLRequest) async -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "https" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Task {
            let (status, body) = await Self.reply?(request) ?? (500, Data())
            let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: [
                                            "Content-Type": "text/event-stream", "X-Fusion-Hosted-Protocol": "1"
                                           ])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
