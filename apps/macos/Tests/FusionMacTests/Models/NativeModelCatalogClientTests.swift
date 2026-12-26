import Foundation
import XCTest
@testable import FusionMac

private final class CatalogURLProtocol: URLProtocol, @unchecked Sendable {
    enum Scenario: Sendable {
        case response(Int, [String: String], [Data])
        case failure(Int)
        case hang
        case redirect
    }
    final class State: @unchecked Sendable {
        let lock = NSLock()
        var scenarios: [Scenario] = [.hang]
        var requests: [URLRequest] = []
        var stopped = 0
        func reset(_ scenario: Scenario) { reset([scenario]) }
        func reset(_ scenarios: [Scenario]) {
            lock.lock(); defer { lock.unlock() }
            self.scenarios = scenarios.isEmpty ? [.hang] : scenarios
            requests = []
            stopped = 0
        }
        func capture(_ request: URLRequest) -> Scenario {
            lock.lock(); defer { lock.unlock() }
            var captured = request
            if captured.httpBody == nil, let stream = captured.httpBodyStream {
                stream.open()
                var bytes = [UInt8](repeating: 0, count: 4096)
                let count = stream.read(&bytes, maxLength: bytes.count)
                stream.close()
                if count > 0 { captured.httpBody = Data(bytes.prefix(count)) }
            }
            requests.append(captured)
            if scenarios.count > 1 { return scenarios.removeFirst() }
            return scenarios[0]
        }
        func snapshot() -> ([URLRequest], Int) { lock.lock(); defer { lock.unlock() }; return (requests, stopped) }
        func stop() { lock.lock(); defer { lock.unlock() }; stopped += 1 }
    }
    static let state = State()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        switch Self.state.capture(request) {
        case .response(let status, let headers, let chunks):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let code): client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: code, userInfo: [NSLocalizedDescriptionKey: "server-secret-body"]))
        case .hang: break
        case .redirect:
            let response = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": "http://10.168.1.99/steal"])!
            let redirect = URLRequest(url: URL(string: "http://10.168.1.99/steal")!)
            client?.urlProtocol(self, wasRedirectedTo: redirect, redirectResponse: response)
        }
    }
    override func stopLoading() { Self.state.stop() }
}

private final class SequentialProbeSource: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [NativeLocalNetworkProbeResult]
    private(set) var connections: [FakeLocalNetworkProbeConnection] = []

    init(_ results: [NativeLocalNetworkProbeResult]) {
        self.results = results
    }

    func makeConnection(host: String, port: UInt16) -> any NativeLocalNetworkProbeConnection {
        lock.lock(); defer { lock.unlock() }
        let result = results.isEmpty ? .inconclusive : results.removeFirst()
        let connection = FakeLocalNetworkProbeConnection(result)
        connections.append(connection)
        return connection
    }
}

final class NativeModelCatalogClientTests: XCTestCase {
    private func client(probe: NativeLocalNetworkProbe = .init(),
                        retryDelay: Duration = .zero,
                        secondRetryDelay: Duration = .zero,
                        sleeper: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) -> NativeModelCatalogClient {
        NativeModelCatalogClient(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CatalogURLProtocol.self]
            return configuration
        }, localNetworkProbe: probe,
           localNetworkRetryDelay: retryDelay,
           localNetworkSecondRetryDelay: secondRetryDelay,
           sleeper: sleeper)
    }
    func testDiscoverySendsExactEndpointAndOptionalKeyWithoutDummyAuthentication() async throws {
        let body = Data(#"{"data":[{"id":"z"},{"id":"a"},{"id":"a"}]}"#.utf8)
        CatalogURLProtocol.state.reset(.response(200, [:], [body]))
        let models = try await client().models(kind: .litellm, baseURL: "http://10.168.1.146:31031/proxy", apiKey: "fixture-key")
        XCTAssertEqual(models, ["a", "z"])
        let request = try XCTUnwrap(CatalogURLProtocol.state.snapshot().0.first)
        XCTAssertEqual(request.url?.absoluteString, "http://10.168.1.146:31031/proxy/v1/models")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
        CatalogURLProtocol.state.reset(.response(200, [:], [body]))
        _ = try await client().models(kind: .llamacpp, baseURL: "http://127.0.0.1:8080/v1", apiKey: nil)
        XCTAssertNil(CatalogURLProtocol.state.snapshot().0.first?.value(forHTTPHeaderField: "Authorization"))
    }
    func testOllamaCatalogUsesTagsAndPreservesNativeRoot() async throws {
        CatalogURLProtocol.state.reset(.response(200, [:], [Data(#"{"models":[{"name":"fixture:latest"}]}"#.utf8)]))
        let models = try await client().models(kind: .ollama, baseURL: "http://127.0.0.1:11434/v1", apiKey: nil)
        XCTAssertEqual(models, ["fixture:latest"])
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.first?.url?.path, "/api/tags")
    }
    func testAnthropicCatalogUsesPinnedHTTPSAndVersionWithSyntheticKey() async throws {
        CatalogURLProtocol.state.reset(.response(200, [:], [Data(#"{"data":[{"id":"fixture-model"}]}"#.utf8)]))
        let models = try await client().models(kind: .anthropic, baseURL: "https://api.anthropic.com/v1",
                                               apiKey: "synthetic-key")
        XCTAssertEqual(models, ["fixture-model"])
        let request = try XCTUnwrap(CatalogURLProtocol.state.snapshot().0.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/models")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
    }
    func testAnthropicCatalogMissingKeyStopsBeforeTransport() async throws {
        CatalogURLProtocol.state.reset(.hang)
        do {
            _ = try await client().models(kind: .anthropic, baseURL: "https://api.anthropic.com/v1", apiKey: nil)
            XCTFail("Missing key was accepted")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .authentication)
        }
        XCTAssertTrue(CatalogURLProtocol.state.snapshot().0.isEmpty)
    }
    func testAnthropicCatalogRedirectStopsBeforeForwardingCredential() async throws {
        CatalogURLProtocol.state.reset(.redirect)
        do {
            _ = try await client().models(kind: .anthropic, baseURL: "https://api.anthropic.com/v1",
                                          apiKey: "synthetic-secret")
            XCTFail("Redirect was accepted")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .redirect)
        }
        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.absoluteString, "https://api.anthropic.com/v1/models")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-secret")
    }
    func testCatalogRejectsKeyEchoInModelIDForEachLocalKind() async throws {
        let key = "synthetic-secret"
        for kind in [NativeLocalProviderKind.litellm, .custom, .llamacpp, .ollama] {
            let listField = kind == .ollama ? "models" : "data"
            let idField = kind == .ollama ? "name" : "id"
            let body = try JSONSerialization.data(withJSONObject: [
                listField: [[idField: "available"], [idField: "prefix-\(key)-suffix"]]
            ])
            CatalogURLProtocol.state.reset(.response(200, [:], [body]))

            do {
                _ = try await client().discoveredModels(
                    kind: kind, baseURL: "http://127.0.0.1:8080", apiKey: key
                )
                XCTFail("Catalog echoed the supplied key for \(kind)")
            } catch {
                XCTAssertEqual(error as? NativeModelConnectionError, .invalidResponse)
                XCTAssertFalse(error.localizedDescription.contains(key))
            }
        }
    }
    func testEmptyAndAvailableCatalogsForEachLocalKind() async throws {
        for kind in [NativeLocalProviderKind.litellm, .custom, .llamacpp, .ollama] {
            let listField = kind == .ollama ? "models" : "data"
            let idField = kind == .ollama ? "name" : "id"
            for (rows, expected) in [
                ([[String: String]](), [String]()),
                ([[idField: "available-b"], [idField: "available-a"]], ["available-a", "available-b"])
            ] {
                let body = try JSONSerialization.data(withJSONObject: [listField: rows])
                CatalogURLProtocol.state.reset(.response(200, [:], [body]))
                let models = try await client().models(
                    kind: kind, baseURL: "http://127.0.0.1:8080", apiKey: nil
                )
                XCTAssertEqual(models, expected, "kind: \(kind)")
            }
        }
    }
    func testHTTPStatusAndTransportErrorsAreSafeAndUseful() async throws {
        for (status, expected) in [(401, NativeModelConnectionError.authentication), (403, .authentication), (404, .unsupportedDiscovery), (405, .unsupportedDiscovery), (501, .unsupportedDiscovery), (500, .serverFailure), (503, .serverFailure), (429, .rateLimited), (400, .requestRejected), (422, .requestRejected), (302, .redirect)] {
            CatalogURLProtocol.state.reset(.response(status, [:], [Data("server-secret-body".utf8)]))
            await assertFailure(expected)
        }
        CatalogURLProtocol.state.reset(.failure(NSURLErrorTimedOut))
        await assertFailure(.timedOut)
        CatalogURLProtocol.state.reset(.failure(NSURLErrorCannotConnectToHost))
        await assertFailure(.unreachable)
        for code in [NSURLErrorUserCancelledAuthentication, NSURLErrorUserAuthenticationRequired] {
            CatalogURLProtocol.state.reset(.failure(code))
            await assertFailure(.authentication)
        }
        for code in [NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted] {
            CatalogURLProtocol.state.reset(.failure(code))
            await assertFailure(.secureConnection)
        }
        XCTAssertTrue(NativeModelConnectionError.unreachable.localizedDescription.contains("Local Network"))
    }
    func testOnlyNotConnectedUsesProbeAndOnlyExplicitDenialChangesClassification() async {
        for (state, expected) in [(NativeLocalNetworkProbeResult.denied, NativeModelConnectionError.localNetworkDenied), (.ready, .unreachable), (.inconclusive, .unreachable), (.cancelled, .cancelled)] {
            let connection = FakeLocalNetworkProbeConnection(state)
            let probe = NativeLocalNetworkProbe(factory: { _, _ in connection })
            CatalogURLProtocol.state.reset(.failure(NSURLErrorNotConnectedToInternet))
            do {
                _ = try await client(probe: probe).models(kind: .custom, baseURL: "http://10.168.1.146:31031", apiKey: "synthetic-secret")
                XCTFail("Probe must not return a model discovery success")
            } catch {
                XCTAssertEqual(error as? NativeModelConnectionError, expected)
                XCTAssertFalse(error.localizedDescription.contains("synthetic-secret"))
                XCTAssertFalse(error.localizedDescription.contains("server-secret-body"))
            }
            // A sustained denial now takes a third, confirming probe before the
            // durable warning. The three-request discovery bound is unchanged.
            XCTAssertEqual(connection.snapshot().started, state == .denied ? 3 : 1)
            XCTAssertEqual(connection.snapshot().cancelled, state == .denied ? 3 : 1)
            XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, state == .denied ? 3 : 1)
        }
        let probe = NativeLocalNetworkProbe(factory: { _, _ in
            XCTFail("Other failure must not probe")
            return FakeLocalNetworkProbeConnection(.denied)
        })
        CatalogURLProtocol.state.reset(.failure(NSURLErrorCannotConnectToHost))
        do { _ = try await client(probe: probe).models(kind: .custom, baseURL: "http://10.168.1.146:31031", apiKey: nil) }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .unreachable) }
        CatalogURLProtocol.state.reset(.response(401, [:], []))
        do { _ = try await client(probe: probe).models(kind: .custom, baseURL: "http://10.168.1.146:31031", apiKey: nil) }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .authentication) }
    }
    func testTransientLocalNetworkProbeDenialRetriesFreshDiscoveryBeforeWarning() async throws {
        let body = Data(#"{"data":[{"id":"example-legacy-qwen3.8:27b"}]}"#.utf8)
        CatalogURLProtocol.state.reset([
            .failure(NSURLErrorNotConnectedToInternet),
            .response(200, [:], [body])
        ])
        let connection = FakeLocalNetworkProbeConnection(.denied)
        let probe = NativeLocalNetworkProbe(factory: { _, _ in connection })

        let models = try await client(probe: probe).models(
            kind: .litellm,
            baseURL: "http://10.168.1.146:31031/v1",
            apiKey: "fixture-key"
        )

        XCTAssertEqual(models, ["example-legacy-qwen3.8:27b"])
        XCTAssertEqual(connection.snapshot().started, 1)
        XCTAssertEqual(connection.snapshot().cancelled, 1)
        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requests[0].url, requests[1].url)
        XCTAssertEqual(requests[2].url?.path, "/v1/model/info")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key" })
    }
    func testCancellationDuringLocalNetworkRetryDoesNotStartAnotherDiscovery() async throws {
        CatalogURLProtocol.state.reset(.failure(NSURLErrorNotConnectedToInternet))
        let connection = FakeLocalNetworkProbeConnection(.denied)
        let probe = NativeLocalNetworkProbe(factory: { _, _ in connection })
        let task = Task {
            try await client(probe: probe, retryDelay: .seconds(10)).models(
                kind: .custom,
                baseURL: "http://10.168.1.146:31031",
                apiKey: nil
            )
        }
        for _ in 0..<100 {
            if connection.snapshot().cancelled == 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(connection.snapshot().cancelled, 1)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled retry returned models")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .cancelled)
        }
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 1)
    }
    func testSecondRetryAfterSecondProbeDenialSucceedsAndPreservesHeaders() async throws {
        let body = Data(#"{"data":[{"id":"example-legacy-qwen3.8:27b"}]}"#.utf8)
        CatalogURLProtocol.state.reset([
            .failure(NSURLErrorNotConnectedToInternet),
            .failure(NSURLErrorNotConnectedToInternet),
            .response(200, [:], [body])
        ])
        let connection = FakeLocalNetworkProbeConnection(.denied)
        let probe = NativeLocalNetworkProbe(factory: { _, _ in connection })

        let models = try await client(probe: probe).models(
            kind: .litellm,
            baseURL: "http://10.168.1.146:31031/v1",
            apiKey: "fixture-key"
        )

        XCTAssertEqual(models, ["example-legacy-qwen3.8:27b"])
        XCTAssertEqual(connection.snapshot().started, 2)
        XCTAssertEqual(connection.snapshot().cancelled, 2)
        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.count, 4)
        for req in requests.prefix(3) {
            XCTAssertEqual(req.url?.absoluteString, "http://10.168.1.146:31031/v1/models")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
            XCTAssertEqual(req.value(forHTTPHeaderField: "Accept"), "application/json")
        }
        XCTAssertEqual(requests[3].url?.path, "/v1/model/info")
        XCTAssertEqual(requests[3].value(forHTTPHeaderField: "Authorization"), "Bearer fixture-key")
    }
    func testSecondProbeReadyOrInconclusiveResultsInUnreachableWithoutThirdRequest() async throws {
        for secondResult in [NativeLocalNetworkProbeResult.ready, .inconclusive] {
            CatalogURLProtocol.state.reset([
                .failure(NSURLErrorNotConnectedToInternet),
                .failure(NSURLErrorNotConnectedToInternet),
                .response(200, [:], [Data(#"{"data":[{"id":"should-not-reach"}]}"#.utf8)])
            ])
            let source = SequentialProbeSource([.denied, secondResult])
            let probe = NativeLocalNetworkProbe(factory: { host, port in
                source.makeConnection(host: host, port: port)
            })

            do {
                _ = try await client(probe: probe).models(
                    kind: .custom,
                    baseURL: "http://10.168.1.146:31031",
                    apiKey: nil
                )
                XCTFail("Should have thrown unreachable for second probe \(secondResult)")
            } catch {
                XCTAssertEqual(error as? NativeModelConnectionError, .unreachable)
            }

            let requests = CatalogURLProtocol.state.snapshot().0
            XCTAssertEqual(requests.count, 2)
        }
    }
    func testCancellationDuringSecondWaitProducesCancelledWithoutThirdDiscovery() async throws {
        CatalogURLProtocol.state.reset([
            .failure(NSURLErrorNotConnectedToInternet),
            .failure(NSURLErrorNotConnectedToInternet),
            .response(200, [:], [Data(#"{"data":[{"id":"unreachable-third-discovery"}]}"#.utf8)])
        ])
        let connection = FakeLocalNetworkProbeConnection(.denied)
        let probe = NativeLocalNetworkProbe(factory: { _, _ in connection })

        let secondWaitEntered = expectation(description: "second wait entered")
        final class WaitCounter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func increment() -> Int {
                lock.lock(); defer { lock.unlock() }; count += 1; return count
            }
        }
        let counter = WaitCounter()

        let customSleeper: @Sendable (Duration) async throws -> Void = { _ in
            let callIndex = counter.increment()
            if callIndex == 1 {
                // First wait: complete immediately to advance to the first retry.
                return
            }
            // Second wait: notify the test that we entered wait 2, then wait indefinitely for cancellation.
            secondWaitEntered.fulfill()
            try await Task.sleep(for: .seconds(60))
        }

        let task = Task {
            try await client(probe: probe, sleeper: customSleeper).models(
                kind: .custom,
                baseURL: "http://10.168.1.146:31031",
                apiKey: "fixture-key"
            )
        }

        await fulfillment(of: [secondWaitEntered], timeout: 5)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Cancelled task should not return models")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .cancelled)
        }

        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.count, 2)
    }
    func testAllRetriesFailingWithProbeDeniedClassifiesAsLocalNetworkDenied() async throws {
        CatalogURLProtocol.state.reset([
            .failure(NSURLErrorNotConnectedToInternet),
            .failure(NSURLErrorNotConnectedToInternet),
            .failure(NSURLErrorNotConnectedToInternet)
        ])
        let connection = FakeLocalNetworkProbeConnection(.denied)
        let probe = NativeLocalNetworkProbe(factory: { _, _ in connection })

        do {
            _ = try await client(probe: probe).models(
                kind: .custom,
                baseURL: "http://10.168.1.146:31031",
                apiKey: "fixture-key"
            )
            XCTFail("Should have thrown localNetworkDenied")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .localNetworkDenied)
            XCTAssertFalse(error.localizedDescription.contains("fixture-key"))
        }

        // A third, fresh probe now confirms the verdict before the warning.
        // The request bound is unchanged at three.
        XCTAssertEqual(connection.snapshot().started, 3)
        XCTAssertEqual(connection.snapshot().cancelled, 3)
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 3)
    }

    /// The second probe is taken before the final wait and the final attempt,
    /// so it is stale by the time the verdict is made. A confirming probe that
    /// is no longer denied must report a transient unreachable endpoint rather
    /// than a durable macOS local-network denial.
    func testStaleSecondProbeDenialIsNotReportedAsLocalNetworkDenial() async throws {
        for settledResult in [NativeLocalNetworkProbeResult.ready, .inconclusive] {
            CatalogURLProtocol.state.reset([
                .failure(NSURLErrorNotConnectedToInternet),
                .failure(NSURLErrorNotConnectedToInternet),
                .failure(NSURLErrorNotConnectedToInternet)
            ])
            let source = SequentialProbeSource([.denied, .denied, settledResult])
            let probe = NativeLocalNetworkProbe(factory: { host, port in
                source.makeConnection(host: host, port: port)
            })

            do {
                _ = try await client(probe: probe).models(
                    kind: .custom,
                    baseURL: "http://10.168.1.146:31031",
                    apiKey: "fixture-key"
                )
                XCTFail("Should not have returned models for final probe \(settledResult)")
            } catch {
                XCTAssertEqual(error as? NativeModelConnectionError, .unreachable)
                XCTAssertNotEqual(error as? NativeModelConnectionError, .localNetworkDenied)
                XCTAssertFalse(error.localizedDescription.contains("fixture-key"))
            }

            XCTAssertEqual(source.connections.count, 3)
            XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 3)
        }
    }

    /// The reported launch defect: discovery races local-network authorization,
    /// every bounded attempt fails, and the user's next Refresh Models succeeds
    /// at once. The first call must not have claimed a durable denial.
    func testLaunchRaceReportsUnreachableAndNextRefreshSucceeds() async throws {
        let body = Data(#"{"data":[{"id":"example-legacy-qwen3.8:27b"}]}"#.utf8)
        CatalogURLProtocol.state.reset([
            .failure(NSURLErrorNotConnectedToInternet),
            .failure(NSURLErrorNotConnectedToInternet),
            .failure(NSURLErrorNotConnectedToInternet),
            .response(200, [:], [body])
        ])
        // Authorization settles while the launch attempts are in flight.
        let source = SequentialProbeSource([.denied, .denied, .ready])
        let probe = NativeLocalNetworkProbe(factory: { host, port in
            source.makeConnection(host: host, port: port)
        })
        let catalog = client(probe: probe)

        do {
            _ = try await catalog.models(
                kind: .litellm,
                baseURL: "http://10.168.1.146:31031/v1",
                apiKey: "fixture-key"
            )
            XCTFail("The launch attempt should not have returned models")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .unreachable)
            XCTAssertNotEqual(error as? NativeModelConnectionError, .localNetworkDenied)
        }
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 3)

        // Refresh Models: a fresh request now succeeds with no further probing.
        let models = try await catalog.models(
            kind: .litellm,
            baseURL: "http://10.168.1.146:31031/v1",
            apiKey: "fixture-key"
        )

        XCTAssertEqual(models, ["example-legacy-qwen3.8:27b"])
        XCTAssertEqual(source.connections.count, 3)
        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.count, 5)
        XCTAssertEqual(requests[3].url?.path, "/v1/models")
        XCTAssertEqual(requests[4].url?.path, "/v1/model/info")
    }
    func testRedirectDoesNotSendSecondRequestOrForwardKey() async throws {
        CatalogURLProtocol.state.reset(.redirect)
        await assertFailure(.redirect, key: "synthetic-secret")
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 1)
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.first?.url?.host, "127.0.0.1")
    }
    func testDeclaredAndIncrementalOversizeAreRefused() async throws {
        CatalogURLProtocol.state.reset(.response(200, ["Content-Length": "1048577"], []))
        await assertFailure(.invalidResponse)
        CatalogURLProtocol.state.reset(.response(200, [:], [Data(repeating: 32, count: 700_000), Data(repeating: 32, count: 400_000)]))
        await assertFailure(.invalidResponse)
    }
    func testModelCountIDsAndMalformedPayloadAreBounded() throws {
        let invalid: [Any] = [
            ["data": (0..<257).map { ["id": "model-\($0)"] }],
            ["data": [["id": String(repeating: "x", count: 201)]]],
            ["data": [["id": "line\nbreak"]]], ["data": [["id": " "]]],
            ["data": [["id": 42]]], ["data": NSNull()], ["models": []]
        ]
        for object in invalid {
            XCTAssertThrowsError(try NativeModelCatalogClient.parse(JSONSerialization.data(withJSONObject: object), kind: .custom))
        }
        XCTAssertEqual(try NativeModelCatalogClient.parse(Data(#"{"data":[]}"#.utf8), kind: .custom), [])
        let boundary = ["data": (0..<256).map { ["id": "model-\($0)"] }]
        XCTAssertEqual(try NativeModelCatalogClient.parse(JSONSerialization.data(withJSONObject: boundary), kind: .custom).count, 256)
    }
    func testLiteLLMQwenAcceptsExactNestedContextCapacity() throws {
        let models = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "model_info": {"max_input_tokens": 32768}
            }
          ]
        }
        """#.utf8), kind: .litellm)

        XCTAssertEqual(models, [NativeDiscoveredModel(
            id: "example-legacy-qwen3.8:27b",
            contextAdvertisement: .advertised(32_768)
        )])
    }
    func testLiteLLMQwenAcceptsTopLevelContextCapacityWithinExistingBounds() throws {
        let accepted = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {"id": "example-legacy-qwen3.8:27b", "max_input_tokens": 32768}
          ]
        }
        """#.utf8), kind: .litellm)

        XCTAssertEqual(accepted.first?.contextAdvertisement, .advertised(32_768))

        for rawValue in ["999", "2000001"] {
            let data = Data(#"{"data":[{"id":"example-legacy-qwen3.8:27b","max_input_tokens":\#(rawValue)}]}"#.utf8)
            let model = try XCTUnwrap(
                NativeModelCatalogClient.parseEntries(data, kind: .litellm).first
            )
            XCTAssertEqual(model.contextAdvertisement, .ambiguous, "raw value: \(rawValue)")
        }
    }
    func testNestedContextCapacityIsIgnoredOutsideExactLiteLLMQwenRow() throws {
        let payload = Data(#"""
        {
          "data": [
            {"id": "another-model", "model_info": {"max_input_tokens": 65536}},
            {"id": "example-legacy-qwen3.8:27b", "model_info": {"max_input_tokens": "bad"}}
          ]
        }
        """#.utf8)

        let custom = try NativeModelCatalogClient.parseEntries(payload, kind: .custom)
        XCTAssertEqual(custom.map(\.contextAdvertisement), [.absent, .absent])

        let liteLLM = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {"id": "another-model", "model_info": {"max_input_tokens": 65536}},
            {"id": "another-malformed-model", "model_info": {"max_input_tokens": "bad"}}
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(liteLLM.map(\.contextAdvertisement), [.absent, .absent])
    }
    func testLiteLLMQwenMalformedNestedContextCapacityIsAmbiguousOnlyWhenFieldIsPresent() throws {
        for rawValue in [#""32768""#, "true", "32768.5", "999", "2000001"] {
            let data = Data(#"{"data":[{"id":"example-legacy-qwen3.8:27b","model_info":{"max_input_tokens":\#(rawValue)}}]}"#.utf8)
            let model = try XCTUnwrap(
                NativeModelCatalogClient.parseEntries(data, kind: .litellm).first
            )
            XCTAssertEqual(model.contextAdvertisement, .ambiguous, "raw value: \(rawValue)")
        }

        let unrelated = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {"id": "example-legacy-qwen3.8:27b", "model_info": {"other": "bad"}}
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(unrelated.first?.contextAdvertisement, .absent)
    }
    func testLiteLLMQwenNestedCapacityMustAgreeWithTopLevelAdvertisement() throws {
        let matching = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "context_length": 32768,
              "model_info": {"max_input_tokens": 32768}
            }
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(matching.first?.contextAdvertisement, .advertised(32_768))

        let conflicting = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "context_length": 16384,
              "model_info": {"max_input_tokens": 32768}
            }
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(conflicting.first?.contextAdvertisement, .ambiguous)
    }
    func testLiteLLMQwenAcceptsExactNestedContextLength() throws {
        let models = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "model_info": {"context_length": 32768}
            }
          ]
        }
        """#.utf8), kind: .litellm)

        XCTAssertEqual(models, [NativeDiscoveredModel(
            id: "example-legacy-qwen3.8:27b",
            contextAdvertisement: .advertised(32_768)
        )])
    }
    func testLiteLLMQwenAcceptsEqualNestedContextLengthAndMaxInputTokens() throws {
        let models = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "model_info": {
                "context_length": 32768,
                "max_input_tokens": 32768
              }
            }
          ]
        }
        """#.utf8), kind: .litellm)

        XCTAssertEqual(models, [NativeDiscoveredModel(
            id: "example-legacy-qwen3.8:27b",
            contextAdvertisement: .advertised(32_768)
        )])
    }
    func testLiteLLMQwenRejectsConflictingNestedKeysAsAmbiguous() throws {
        let models = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "model_info": {
                "context_length": 32768,
                "max_input_tokens": 65536
              }
            }
          ]
        }
        """#.utf8), kind: .litellm)

        XCTAssertEqual(models, [NativeDiscoveredModel(
            id: "example-legacy-qwen3.8:27b",
            contextAdvertisement: .ambiguous
        )])
    }
    func testLiteLLMQwenMalformedNestedContextLengthIsAmbiguousOnlyWhenFieldIsPresent() throws {
        for rawValue in [#""32768""#, "true", "32768.5", "999", "2000001"] {
            let data = Data(#"{"data":[{"id":"example-legacy-qwen3.8:27b","model_info":{"context_length":\#(rawValue)}}]}"#.utf8)
            let model = try XCTUnwrap(
                NativeModelCatalogClient.parseEntries(data, kind: .litellm).first
            )
            XCTAssertEqual(model.contextAdvertisement, .ambiguous, "raw value: \(rawValue)")
        }

        let mixedOne = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "model_info": {
                "context_length": 32768,
                "max_input_tokens": "bad"
              }
            }
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(mixedOne.first?.contextAdvertisement, .ambiguous)

        let mixedTwo = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "model_info": {
                "context_length": "bad",
                "max_input_tokens": 32768
              }
            }
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(mixedTwo.first?.contextAdvertisement, .ambiguous)
    }
    func testNestedContextLengthIsIgnoredOutsideExactLiteLLMQwenRow() throws {
        let payload = Data(#"""
        {
          "data": [
            {"id": "another-model", "model_info": {"context_length": 65536}},
            {"id": "example-legacy-qwen3.8:27b", "model_info": {"context_length": "bad"}}
          ]
        }
        """#.utf8)

        let custom = try NativeModelCatalogClient.parseEntries(payload, kind: .custom)
        XCTAssertEqual(custom.map(\.contextAdvertisement), [.absent, .absent])

        let liteLLM = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {"id": "another-model", "model_info": {"context_length": 65536}},
            {"id": "another-malformed-model", "model_info": {"context_length": "bad"}}
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(liteLLM.map(\.contextAdvertisement), [.absent, .absent])

        let ollama = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "models": [
            {"name": "example-legacy-qwen3.8:27b", "model_info": {"context_length": 32768}}
          ]
        }
        """#.utf8), kind: .ollama)
        XCTAssertEqual(ollama.map(\.contextAdvertisement), [.absent])
    }
    func testLiteLLMQwenNestedContextLengthMustAgreeWithTopLevelAdvertisement() throws {
        let matching = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "context_length": 32768,
              "model_info": {"context_length": 32768}
            }
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(matching.first?.contextAdvertisement, .advertised(32_768))

        let conflicting = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "context_length": 16384,
              "model_info": {"context_length": 32768}
            }
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(conflicting.first?.contextAdvertisement, .ambiguous)

        let matchingBoth = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "context_length": 32768,
              "model_info": {"context_length": 32768, "max_input_tokens": 32768}
            }
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(matchingBoth.first?.contextAdvertisement, .advertised(32_768))

        let conflictingBoth = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {
              "id": "example-legacy-qwen3.8:27b",
              "context_length": 16384,
              "model_info": {"context_length": 32768, "max_input_tokens": 32768}
            }
          ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(conflictingBoth.first?.contextAdvertisement, .ambiguous)
    }
    func testTopLevelContextCapacityBehaviorIsUnchanged() throws {
        let models = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
          "data": [
            {"id": "ordinary", "context_length": 65536},
            {"id": "conservative", "context_length": 65536, "max_input_tokens": 32768},
            {"id": "malformed", "context_window": "32768"}
          ]
        }
        """#.utf8), kind: .custom)

        XCTAssertEqual(models, [
            NativeDiscoveredModel(id: "conservative", contextAdvertisement: .advertised(32_768)),
            NativeDiscoveredModel(id: "malformed", contextAdvertisement: .ambiguous),
            NativeDiscoveredModel(id: "ordinary", contextAdvertisement: .advertised(65_536))
        ])
    }
    func testOpenAICatalogListsModelsWithoutGuessingCapabilities() async throws {
        let kind = try XCTUnwrap(NativeLocalProviderKind(rawValue: "openai"))
        CatalogURLProtocol.state.reset(.response(200, [:], [Data(#"""
        {"object":"list","data":[{"id":"gpt-fixture","object":"model","created":1700000000,"owned_by":"fixture"}]}
        """#.utf8)]))
        let rows = try await client().discoveredModels(
            kind: kind, baseURL: "https://api.openai.com/v1", apiKey: "synthetic-secret"
        )
        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, ["https://api.openai.com/v1/models"])
        XCTAssertEqual(requests.first?.httpMethod, "GET")
        XCTAssertEqual(rows.map(\.id), ["gpt-fixture"])
        let model = try XCTUnwrap(rows.first)
        XCTAssertNil(metadata(model, "supportsFunctionCalling"))
        XCTAssertNil(metadata(model, "supportsReasoning"))
        XCTAssertNil(metadata(model, "supportsVision"))
    }

    func testOpenRouterCatalogUsesDocumentedMetadataWithoutGuessingMissingCapabilities() throws {
        let kind = try XCTUnwrap(NativeLocalProviderKind(rawValue: "openrouter"))
        let rows = try NativeModelCatalogClient.parseEntries(Data(#"""
        {"data":[
          {"id":"vendor/vision","name":"Vision model","context_length":128000,
           "top_provider":{"max_completion_tokens":4096},
           "supported_parameters":["tools","reasoning"],
           "architecture":{"input_modalities":["text","image"]}},
          {"id":"vendor/unknown"}
        ]}
        """#.utf8), kind: kind)
        XCTAssertEqual(rows.map(\.id), ["vendor/unknown", "vendor/vision"])
        XCTAssertEqual(rows[1].contextAdvertisement, .advertised(128_000))
        XCTAssertEqual(metadata(rows[1], "displayName") as? String, "Vision model")
        XCTAssertEqual(metadata(rows[1], "maxOutputTokens") as? Int, 4096)
        XCTAssertEqual(metadata(rows[1], "supportsFunctionCalling") as? Bool, true)
        XCTAssertEqual(metadata(rows[1], "supportsReasoning") as? Bool, true)
        XCTAssertEqual(metadata(rows[1], "supportsVision") as? Bool, true)
        XCTAssertNil(metadata(rows[0], "supportsFunctionCalling"))
        XCTAssertNil(metadata(rows[0], "supportsVision"))
    }
    func testOpenRouterPublicCatalogRedirectStopsBeforeForwardingCredential() async throws {
        let kind = try XCTUnwrap(NativeLocalProviderKind(rawValue: "openrouter"))
        CatalogURLProtocol.state.reset(.redirect)
        do {
            _ = try await client().discoveredModels(
                kind: kind, baseURL: "https://openrouter.ai/api/v1", apiKey: "synthetic-secret"
            )
            XCTFail("Public catalog redirect was accepted")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .redirect)
        }
        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.absoluteString, "https://openrouter.ai/api/v1/models")
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-secret")
    }
    func testHostedCatalogAcceptsThreeHundredRowsAbovePrivateByteLimit() async throws {
        let kind = try XCTUnwrap(NativeLocalProviderKind(rawValue: "openrouter"))
        let rows = (0..<300).map { ["id": "model-\($0)", "description": String(repeating: "x", count: 4000)] }
        let body = try JSONSerialization.data(withJSONObject: ["data": rows])
        XCTAssertGreaterThan(body.count, NativeModelCatalogClient.maximumBytes)
        CatalogURLProtocol.state.reset(.response(200, [:], [body]))
        let models = try await client().discoveredModels(
            kind: kind, baseURL: "https://openrouter.ai/api/v1", apiKey: nil
        )
        XCTAssertEqual(models.count, 300)
        XCTAssertEqual(models.first?.id, "model-0")
    }
    func testHostedCatalogStillRejectsDeclaredPayloadOverFourMiB() async throws {
        let kind = try XCTUnwrap(NativeLocalProviderKind(rawValue: "openrouter"))
        CatalogURLProtocol.state.reset(.response(200, ["Content-Length": "4194305"], []))
        do {
            _ = try await client().discoveredModels(
                kind: kind, baseURL: "https://openrouter.ai/api/v1", apiKey: nil
            )
            XCTFail("Oversized hosted catalog was accepted")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .invalidResponse)
        }
    }
    func test74NQwenCatalogFixtureSeparatesAdvertisementFromHistorical8KProof() async throws {
        CatalogURLProtocol.state.reset([
            .response(200, [:], [Data(#"{"data":[{"id":"example-legacy-qwen3.8:27b"},{"id":"example-legacy-qwen4:35b"}]}"#.utf8)]),
            .response(200, [:], [Data(#"""
            {"data":[
              {"model_name":"example-legacy-qwen3.8:27b","model_info":{"max_input_tokens":131072,"supports_function_calling":true}},
              {"model_name":"example-legacy-qwen4:35b","model_info":{"max_input_tokens":131072,"supports_function_calling":true}}
            ]}
            """#.utf8)])
        ])
        let endpoint = "http://127.0.0.1:8080"
        let models = try await client().discoveredModels(kind: .litellm, baseURL: endpoint, apiKey: nil)
        XCTAssertEqual(models.map(\.id), ["example-legacy-qwen3.8:27b", "example-legacy-qwen4:35b"])
        for model in models {
            XCTAssertEqual(model.contextAdvertisement, .advertised(131_072))
            XCTAssertNil(model.maxOutputTokens)
            let proof = try NativeModelContextLiveProof(kind: .litellm, baseURL: endpoint,
                modelID: model.id, serverObservedInputTokens: 122_349,
                requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
            let capacity = NativeModelContextCapacity(limit: 130_541, provenance: .advertised)
                .applying(liveProof: proof, kind: .litellm, baseURL: endpoint, modelID: model.id)
            let policy = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
                providerMaximumOutputTokens: model.maxOutputTokens)
            XCTAssertEqual(capacity.limit, 130_541)
            XCTAssertEqual(capacity.provenOutputReserveTokens, 8_192)
            print("74N fixture model=\(model.id) advertisedContext=131072 advertisedOutput=absent proofInput=122349 proofReserve=8192 verifiedContext=\(capacity.limit) requestOutput=\(policy.maximumOutputTokens) nativeInput=\(policy.budget.maximumEstimatedInputTokens)")
        }
        let fallback = try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation)
        print("74N fixture fallbackContext=\(fallback.capacity.limit) requestOutput=\(fallback.maximumOutputTokens) nativeInput=\(fallback.budget.maximumEstimatedInputTokens)")
        XCTAssertEqual(fallback.capacity.limit, 16_384)
        XCTAssertEqual(fallback.maximumOutputTokens, 8_192)
        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/models", "/v1/model/info"])
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == nil })
    }

    func testLiteLLMModelInfoEnrichesOnlyListedModelsWithOneOptionalRequest() async throws {
        CatalogURLProtocol.state.reset([
            .response(200, [:], [Data(#"{"data":[{"id":"model-a"}]}"#.utf8)]),
            .response(200, [:], [Data(#"""
            {"data":[
              {"model_name":"model-a","model_info":{"display_name":"Model A","max_input_tokens":32768,
               "max_output_tokens":2048,"supports_function_calling":true,"supports_vision":false}},
              {"model_name":"unlisted","model_info":{"max_input_tokens":65536}}
            ]}
            """#.utf8)])
        ])
        let models = try await client().discoveredModels(
            kind: .litellm, baseURL: "http://127.0.0.1:8080", apiKey: nil
        )
        XCTAssertEqual(models.map(\.id), ["model-a"])
        XCTAssertEqual(models[0].contextAdvertisement, .advertised(32_768))
        XCTAssertEqual(metadata(models[0], "displayName") as? String, "Model A")
        XCTAssertEqual(metadata(models[0], "maxOutputTokens") as? Int, 2048)
        XCTAssertEqual(metadata(models[0], "supportsFunctionCalling") as? Bool, true)
        XCTAssertEqual(metadata(models[0], "supportsVision") as? Bool, false)
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.map { $0.url?.path }, ["/v1/models", "/v1/model/info"])
    }
    func testLiteLLMOptionalInfoFailureRetainsCatalog() async throws {
        CatalogURLProtocol.state.reset([
            .response(200, [:], [Data(#"{"data":[{"id":"model-a"}]}"#.utf8)]),
            .response(404, [:], [])
        ])
        let models = try await client().discoveredModels(
            kind: .litellm, baseURL: "http://127.0.0.1:8080", apiKey: nil
        )
        XCTAssertEqual(models.map(\.id), ["model-a"])
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 2)
    }
    func testLiteLLMInfoJoinsListedIDsByExactUTF8Bytes() async throws {
        let nfc = "Caf\u{e9}"
        let nfd = "Cafe\u{301}"
        let list = try JSONSerialization.data(withJSONObject: ["data": [["id": nfc]]])
        let info = try JSONSerialization.data(withJSONObject: ["data": [
            ["model_name": nfd, "model_info": ["supports_function_calling": false, "max_input_tokens": 8192]]
        ]])
        CatalogURLProtocol.state.reset([.response(200, [:], [list]), .response(200, [:], [info])])
        let models = try await client().discoveredModels(
            kind: .litellm, baseURL: "http://127.0.0.1:8080", apiKey: nil
        )
        let model = try XCTUnwrap(models.first)
        XCTAssertEqual(Data(model.id.utf8), Data(nfc.utf8))
        XCTAssertEqual(model.contextAdvertisement, .absent)
        XCTAssertNil(model.supportsFunctionCalling)
    }
    func testLiteLLMDuplicateInfoKeepsMinimumContextAndInvalidatesMalformed() async throws {
        let list = Data(#"{"data":[{"id":"valid"},{"id":"malformed"}]}"#.utf8)
        let info = Data(#"""
        {"data":[
          {"model_name":"valid","model_info":{"max_input_tokens":65536}},
          {"model_name":"valid","model_info":{"max_input_tokens":32768}},
          {"model_name":"malformed","model_info":{"max_input_tokens":32768}},
          {"model_name":"malformed","model_info":{"max_input_tokens":"bad"}}
        ]}
        """#.utf8)
        CatalogURLProtocol.state.reset([.response(200, [:], [list]), .response(200, [:], [info])])
        let models = try await client().discoveredModels(
            kind: .litellm, baseURL: "http://127.0.0.1:8080", apiKey: nil
        )
        XCTAssertEqual(models.map(\.id), ["malformed", "valid"])
        XCTAssertEqual(models.map(\.contextAdvertisement), [.ambiguous, .advertised(32_768)])
    }
    func testOllamaSelectedDetailUsesOneShowRequestAndDoesNotTreatTrainingLengthAsActive() async throws {
        CatalogURLProtocol.state.reset(.response(200, [:], [Data(#"""
        {"capabilities":["completion","tools","vision","thinking"],
         "model_info":{"llama.context_length":131072}}
        """#.utf8)]))
        let result = try await client().modelDetails(
            kind: .ollama, baseURL: "http://127.0.0.1:11434", apiKey: nil, modelID: "fixture:latest"
        )
        let detail = try XCTUnwrap(result)
        XCTAssertEqual(detail.id, "fixture:latest")
        XCTAssertEqual(detail.contextAdvertisement, .absent)
        XCTAssertEqual(detail.supportsFunctionCalling, true)
        XCTAssertEqual(detail.supportsVision, true)
        XCTAssertEqual(detail.supportsReasoning, true)
        let requests = CatalogURLProtocol.state.snapshot().0
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.path, "/api/show")
        XCTAssertEqual(requests.first?.httpMethod, "POST")
        let body = try XCTUnwrap(requests.first?.httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? [String: String], ["model": "fixture:latest"])
    }
    func testLlamaCatalogActiveContextSkipsOptionalProperties() async throws {
        let list = Data(#"{"data":[{"id":"fixture-a","meta":{"n_ctx":131072,"n_ctx_train":262144}}]}"#.utf8)
        CatalogURLProtocol.state.reset(.response(200, [:], [list]))
        let models = try await client().discoveredModels(
            kind: .llamacpp, baseURL: "http://127.0.0.1:8080", apiKey: nil)
        XCTAssertEqual(models.first?.contextAdvertisement, .advertised(131_072))
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.map { $0.url?.path }, ["/v1/models"])
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.map { $0.httpMethod }, ["GET"])
    }

    func testLlamaActiveCatalogContextIgnoresTrainingAndUnrelatedTopLevelFields() throws {
        let models = try NativeModelCatalogClient.parseEntries(Data(#"""
        {"data":[
          {"id":"active","context_length":8192,"meta":{"n_ctx":65536,"n_ctx_train":262144}},
          {"id":"training-only","n_ctx":131072,"context_length":131072,"meta":{"n_ctx_train":262144}}
        ]}
        """#.utf8), kind: .llamacpp)
        XCTAssertEqual(models.first { $0.id == "active" }?.contextAdvertisement, .advertised(65_536))
        XCTAssertEqual(models.first { $0.id == "training-only" }?.contextAdvertisement, .absent)
    }

    func testLlamaCatalogMalformedAndConflictingActiveContextRemainAmbiguous() throws {
        for value in ["true", "null", "0", "-1", "999", "2000001", "8192.5", "\"8192\""] {
            let json = "{\"data\":[{\"id\":\"fixture\",\"meta\":{\"n_ctx\":8192}},{\"id\":\"fixture\",\"meta\":{\"n_ctx\":\(value)}}]}"
            let models = try NativeModelCatalogClient.parseEntries(Data(json.utf8), kind: .llamacpp)
            XCTAssertEqual(models.first?.contextAdvertisement, .ambiguous, value)
        }
        for json in [
            #"{"data":[{"id":"fixture","meta":{"n_ctx":8192}},{"id":"fixture","meta":{"n_ctx":16384}}]}"#,
            #"{"data":[{"id":"fixture","meta":false},{"id":"fixture","meta":{"n_ctx":8192}}]}"#
        ] {
            XCTAssertEqual(try NativeModelCatalogClient.parseEntries(Data(json.utf8), kind: .llamacpp).first?.contextAdvertisement, .ambiguous)
        }
        let repeated = Data(#"{"data":[{"id":"fixture","meta":{"n_ctx":8192}},{"id":"fixture","meta":{"n_ctx":8192}}]}"#.utf8)
        XCTAssertEqual(try NativeModelCatalogClient.parseEntries(repeated, kind: .llamacpp).first?.contextAdvertisement, .advertised(8192))
    }

    func testLlamaOptionalPropertiesCannotEraseAmbiguousCatalogContext() async throws {
        let list = Data(#"{"data":[{"id":"fixture-a","meta":{"n_ctx":true}},{"id":"fixture-b"}]}"#.utf8)
        let props = Data(#"{"model_alias":"fixture-a","default_generation_settings":{"n_ctx":8192}}"#.utf8)
        CatalogURLProtocol.state.reset([.response(200, [:], [list]), .response(200, [:], [props])])
        let models = try await client().discoveredModels(
            kind: .llamacpp, baseURL: "http://127.0.0.1:8080", apiKey: nil)
        XCTAssertEqual(models.first { $0.id == "fixture-a" }?.contextAdvertisement, .ambiguous)
        XCTAssertEqual(models.first { $0.id == "fixture-b" }?.contextAdvertisement, .absent)
    }

    func testLlamaPropertiesContextRequiresExactModelAlias() async throws {
        let list = Data(#"{"data":[{"id":"fixture-a"},{"id":"fixture-b"}]}"#.utf8)
        let props = Data(#"{"model_alias":"fixture-a","default_generation_settings":{"n_ctx":8192},"n_ctx_train":131072}"#.utf8)
        CatalogURLProtocol.state.reset([.response(200, [:], [list]), .response(200, [:], [props])])
        let models = try await client().discoveredModels(
            kind: .llamacpp, baseURL: "http://127.0.0.1:8080", apiKey: nil
        )
        XCTAssertEqual(models.map(\.contextAdvertisement), [.advertised(8192), .absent])
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.map { $0.url?.path }, ["/v1/models", "/props"])
    }
    func testOptionalLiteLLMInfoCancellationPropagates() async throws {
        CatalogURLProtocol.state.reset([
            .response(200, [:], [Data(#"{"data":[{"id":"model-a"}]}"#.utf8)]), .hang
        ])
        let task = Task { try await client().discoveredModels(kind: .litellm, baseURL: "http://127.0.0.1:8080", apiKey: nil) }
        for _ in 0..<100 {
            if CatalogURLProtocol.state.snapshot().0.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled optional detail returned a catalog") }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .cancelled) }
    }
    private func metadata(_ model: NativeDiscoveredModel, _ name: String) -> Any? {
        Mirror(reflecting: model).children.first { $0.label == name }.flatMap { child in
            let value = Mirror(reflecting: child.value)
            return value.displayStyle == .optional ? value.children.first?.value : child.value
        }
    }
    func testCancellationBeforeStartAndDuringHungLoadJoinWithoutResults() async throws {
        CatalogURLProtocol.state.reset(.hang)
        let client = client()
        let task = Task { try await client.models(kind: .custom, baseURL: "http://127.0.0.1:8080", apiKey: nil) }
        for _ in 0..<100 {
            if !CatalogURLProtocol.state.snapshot().0.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled discovery returned results") }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .cancelled) }
        let before = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.models(kind: .custom, baseURL: "http://127.0.0.1:8080", apiKey: nil)
        }
        do { _ = try await before.value; XCTFail("Pre-cancelled discovery returned results") }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .cancelled) }
        XCTAssertEqual(CatalogURLProtocol.state.snapshot().0.count, 1)
    }
    private func assertFailure(_ expected: NativeModelConnectionError, key: String? = nil) async {
        do { _ = try await client().models(kind: .custom, baseURL: "http://127.0.0.1:8080", apiKey: key); XCTFail("Expected fixed error") }
        catch {
            XCTAssertEqual(error as? NativeModelConnectionError, expected)
            XCTAssertFalse(error.localizedDescription.contains("server-secret-body"))
            XCTAssertFalse(error.localizedDescription.contains("synthetic-secret"))
        }
    }
}
