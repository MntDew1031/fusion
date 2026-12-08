import XCTest
import Foundation
import FusionCore
@testable import FusionMac

final class NativeChatGPTCatalogTests: XCTestCase {
    func testUsesReportedSlugsOrderAndVisibilityWithoutInventingReasoning() throws {
        let rows: [[String: Any]] = [
            ["slug": "new-model", "display_name": "New model", "visibility": "list", "reasoning": ["high"]],
            ["slug": "hidden-model", "display_name": "Hidden", "visibility": "hide"],
            ["slug": "previous-model", "display_name": "Previous", "visibility": "list"]
        ]
        let models = try NativeChatGPTCatalogClient.parse(JSONSerialization.data(withJSONObject: ["models": rows]))
        XCTAssertEqual(models.map(\.id), ["new-model", "previous-model"])
        XCTAssertEqual(models.map(\.model), ["new-model", "previous-model"])
        XCTAssertEqual(models.map(\.displayName), ["New model", "Previous"])
        XCTAssertTrue(models.allSatisfy { $0.reasoningEfforts == nil && $0.defaultReasoningEffort == nil })
    }

    func testPreservesExactUnicodeSlugButRejectsAmbiguousDuplicates() throws {
        let decomposed = "mode\u{301}l"
        let encoded = try catalog([decomposed])
        XCTAssertEqual(Array(try NativeChatGPTCatalogClient.parse(encoded)[0].id.utf8), Array(decomposed.utf8))
        XCTAssertThrowsError(try NativeChatGPTCatalogClient.parse(catalog([decomposed, "modél"])))
        XCTAssertThrowsError(try NativeChatGPTCatalogClient.parse(catalog(["same", "same"])))
    }

    func testMalformedHiddenRowsCannotConcealAmbiguousCatalog() throws {
        for raw in [
            #"{"models":[{"slug":"a","display_name":"A","visibility":"list","slug":"b"}]}"#,
            #"{"models":[{"slug":"a","display_name":"A","visibility":true}]}"#,
            #"{"models":[{"slug":"a","display_name":"A","visibility":"hide"},{"slug":"a","display_name":"B","visibility":"list"}]}"#,
            #"{"models":[{"slug":"x\n","display_name":"A","visibility":"hide"}]}"#,
            #"{"data":[]}"#
        ] {
            XCTAssertThrowsError(try NativeChatGPTCatalogClient.parse(Data(raw.utf8)))
        }
        XCTAssertThrowsError(try NativeChatGPTCatalogClient.parse(Data(repeating: 32, count: NativeChatGPTCatalogClient.maximumBytes + 1)))
        XCTAssertThrowsError(try NativeChatGPTCatalogClient.parse(catalog((0...1000).map { "model-\($0)" })))
        XCTAssertEqual(try NativeChatGPTCatalogClient.parse(catalog([])), [])
    }

    func testCatalogRequestUsesOnlyFixedOriginAndExplicitBearer() async throws {
        let transport = CaptureTransport(data: try catalog(["synthetic"]))
        let models = try await NativeChatGPTCatalogClient(transport: transport).models(accessToken: "synthetic.token")
        XCTAssertEqual(models.map(\.id), ["synthetic"])
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].url, NativeChatGPTCatalogClient.endpoint)
        XCTAssertEqual(requests[0].httpMethod, "GET")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer synthetic.token")
        XCTAssertNil(requests[0].httpBody)
        XCTAssertFalse(requests[0].httpShouldHandleCookies)
        let limits = await transport.limits
        XCTAssertEqual(limits, [NativeChatGPTCatalogClient.maximumBytes])
    }

    func testMetadataRichCatalogExceedingOldLimitUsesBoundedCapacity() async throws {
        let slugs = (0..<64).map { "model-\($0)" }
        let rows = slugs.map {
            ["slug": $0, "display_name": "Synthetic", "visibility": "list",
             "description": String(repeating: "m", count: 4096)]
        }
        let data = try JSONSerialization.data(withJSONObject: ["models": rows])
        XCTAssertGreaterThan(data.count, 256 * 1024)
        let transport = CaptureTransport(data: data)
        let models = try await NativeChatGPTCatalogClient(transport: transport).models(accessToken: "synthetic")
        XCTAssertEqual(models.map(\.id), slugs)
        XCTAssertTrue(models.allSatisfy { $0.reasoningEfforts == nil && $0.defaultReasoningEffort == nil })
        let limits = await transport.limits
        XCTAssertEqual(limits, [4 * 1024 * 1024])
    }

    func testCatalogAcceptsExactCapacityAndRefusesOneByteOver() throws {
        let capacity = 4 * 1024 * 1024
        var data = try catalog(["synthetic"])
        data.append(Data(repeating: 32, count: capacity - data.count))
        XCTAssertEqual(data.count, capacity)
        XCTAssertEqual(try NativeChatGPTCatalogClient.parse(data).map(\.id), ["synthetic"])
        data.append(32)
        XCTAssertThrowsError(try NativeChatGPTCatalogClient.parse(data)) {
            XCTAssertEqual($0 as? NativeChatGPTCatalogFailure, .responseLimit)
        }
    }

    func testRejectsInjectionRedirectWrongOriginErrorAndUnexpectedBody() async throws {
        let transport = CaptureTransport(data: try catalog(["synthetic"]))
        let client = NativeChatGPTCatalogClient(transport: transport)
        for token in ["", "bad\r\nInjected: yes", "Bearer token", String(repeating: "a", count: 65_537)] {
            do { _ = try await client.models(accessToken: token); XCTFail("Invalid token admitted") }
            catch { XCTAssertEqual(error as? NativeIdentityError, .invalidSecret) }
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 0)
        for (status, url, mime, expected) in [
            (302, NativeChatGPTCatalogClient.endpoint, "application/json", NativeChatGPTCatalogFailure.redirect),
            (200, URL(string: "https://example.invalid/v1/models")!, "application/json", .redirect),
            (401, NativeChatGPTCatalogClient.endpoint, "application/json", .httpStatus(401)),
            (403, NativeChatGPTCatalogClient.endpoint, "application/json", .httpStatus(403)),
            (429, NativeChatGPTCatalogClient.endpoint, "application/json", .httpStatus(429)),
            (503, NativeChatGPTCatalogClient.endpoint, "application/json", .httpStatus(503)),
            (200, NativeChatGPTCatalogClient.endpoint, "text/html", .contentType)
        ] {
            let invalid = CaptureTransport(data: try catalog([]), status: status, url: url, mime: mime)
            do { _ = try await NativeChatGPTCatalogClient(transport: invalid).models(accessToken: "synthetic"); XCTFail("Invalid result admitted") }
            catch { XCTAssertEqual(error as? NativeChatGPTCatalogFailure, expected) }
        }
    }

    func testCatalogFailuresExposeOnlyFixedCategoriesWithoutResponseOrTokenText() async throws {
        let secret = "synthetic-secret-do-not-display"
        let cases: [(Data, NativeChatGPTCatalogFailure)] = [
            (Data("invalid \(secret)".utf8), .json),
            (Data(#"{"models":[],"models":[]}"#.utf8), .json),
            (Data("{\"error\":\"\(secret)\"}".utf8), .envelope),
            (Data("{\"models\":[{\"slug\":\"\(secret)\"}]}".utf8), .row),
            (try catalog((0...1000).map { "model-\($0)" }), .catalogLimit),
            (Data(repeating: 32, count: NativeChatGPTCatalogClient.maximumBytes + 1), .responseLimit)
        ]
        for (data, expected) in cases {
            let client = NativeChatGPTCatalogClient(transport: CaptureTransport(data: data))
            do { _ = try await client.models(accessToken: secret); XCTFail("Invalid catalog admitted") }
            catch {
                let failure = try XCTUnwrap(error as? NativeChatGPTCatalogFailure)
                XCTAssertEqual(failure, expected)
                XCTAssertFalse(failure.message.contains(secret))
                XCTAssertFalse(String(reflecting: failure).contains(secret))
            }
        }
        let client = NativeChatGPTCatalogClient(transport: CaptureTransport(data: Data(secret.utf8), status: 403))
        do { _ = try await client.models(accessToken: secret); XCTFail("Rejected catalog admitted") }
        catch {
            let failure = try XCTUnwrap(error as? NativeChatGPTCatalogFailure)
            XCTAssertEqual(failure, .httpStatus(403))
            XCTAssertEqual(failure.message, "ChatGPT model catalog request failed (HTTP 403). Account state was retained.")
            XCTAssertFalse(String(reflecting: failure).contains(secret))
        }
    }

    func testTypedTransportFailuresSurviveAndUnknownErrorsAreSanitized() async throws {
        let cases: [(any Error, NativeChatGPTCatalogFailure)] = [
            (NativeIdentityError.redirectRejected, .redirect),
            (NativeIdentityError.responseTooLarge, .responseLimit),
            (NativeIdentityError.invalidResponse, .envelope),
            (NativeIdentityError.transportUnavailable, .transport),
            (NSError(domain: "synthetic-secret", code: 1,
                     userInfo: [NSLocalizedDescriptionKey: "Bearer synthetic-secret"]), .transport)
        ]
        for (error, expected) in cases {
            let client = NativeChatGPTCatalogClient(transport: FailingCatalogTransport(error: error))
            do { _ = try await client.models(accessToken: "synthetic"); XCTFail("Transport failure admitted") }
            catch {
                let failure = try XCTUnwrap(error as? NativeChatGPTCatalogFailure)
                XCTAssertEqual(failure, expected)
                XCTAssertFalse(failure.message.contains("synthetic-secret"))
                XCTAssertFalse(String(reflecting: failure).contains("synthetic-secret"))
            }
        }
        let client = NativeChatGPTCatalogClient(transport: FailingCatalogTransport(error: CancellationError()))
        do { _ = try await client.models(accessToken: "synthetic"); XCTFail("Cancellation admitted") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    private func catalog(_ slugs: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["models": slugs.map {
            ["slug": $0, "display_name": "Synthetic", "visibility": "list"]
        }])
    }
}

private struct FailingCatalogTransport: NativeHTTPTransport {
    let error: any Error
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult { throw error }
}

private actor CaptureTransport: NativeHTTPTransport {
    let result: NativeHTTPResult
    var requests: [URLRequest] = []
    var limits: [Int] = []
    init(data: Data, status: Int = 200, url: URL = NativeChatGPTCatalogClient.endpoint, mime: String = "application/json") {
        result = NativeHTTPResult(statusCode: status, url: url, mimeType: mime, data: data)
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request); limits.append(maximumResponseBytes)
        return result
    }
}
