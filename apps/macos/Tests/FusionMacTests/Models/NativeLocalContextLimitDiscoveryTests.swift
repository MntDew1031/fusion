import Foundation
import XCTest
@testable import FusionMac

private final class M82CatalogURLProtocol: URLProtocol, @unchecked Sendable {
    final class Router: @unchecked Sendable {
        let lock = NSLock()
        var handlers: [String: (Int, Data)] = [:]
        var requestedPaths: [String] = []

        func reset(_ handlers: [String: (Int, Data)]) {
            lock.lock()
            defer { lock.unlock() }
            self.handlers = handlers
            self.requestedPaths = []
        }

        func lookup(_ url: URL) -> (Int, Data) {
            lock.lock()
            defer { lock.unlock() }
            requestedPaths.append(url.path)
            if let exact = handlers[url.absoluteString] { return exact }
            if let byPath = handlers[url.path] { return byPath }
            return (404, Data("{}".utf8))
        }
    }

    static let router = Router()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url ?? URL(string: "http://127.0.0.1/")!
        let (status, body) = Self.router.lookup(url)
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor M82NamedPersistence: NativeNamedModelPersisting {
    var document: NativeNamedModelDocument?
    init(_ document: NativeNamedModelDocument?) { self.document = document }
    func load() -> NativeNamedModelDocument? { document }
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}

private actor M82NamedVault: NativeNamedModelCredentialVault {
    var values: [NativeNamedModelKeyScope: String] = [:]
    func load(_ scope: NativeNamedModelKeyScope) -> String? { values[scope] }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) { values[scope] = value }
}

@MainActor private final class M82MemoryPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

@MainActor final class NativeLocalContextLimitDiscoveryTests: XCTestCase {
    private func makeCatalogClient() -> NativeModelCatalogClient {
        NativeModelCatalogClient(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [M82CatalogURLProtocol.self]
            return config
        })
    }

    func testOllamaCatalogDiscoveryReadsApiPsContextLengthAndIgnoresApiShowTrainingSize() async throws {
        let base = "http://127.0.0.1:11434"
        M82CatalogURLProtocol.router.reset([
            base + "/api/tags": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8)),
            base + "/api/ps": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":32768}]}"#.utf8)),
            base + "/api/show": (200, Data(#"{"model_info":{"general.context_length":262144},"capabilities":["tools"]}"#.utf8)),
        ])

        let client = makeCatalogClient()
        let models = try await client.discoveredModels(kind: .ollama, baseURL: base, apiKey: nil)
        XCTAssertEqual(models.map(\.id), ["local-test-9b"])
        XCTAssertEqual(models.first?.contextAdvertisement, .advertised(32_768),
                       "Ollama catalog discovery must read active context_length from /api/ps")

        let details = try await client.modelDetails(kind: .ollama, baseURL: base, apiKey: nil, modelID: "local-test-9b")
        XCTAssertNil(details?.contextLimit,
                     "Training context_length from /api/show must remain ignored")
    }

    func testNamedConnectionUsesServerReportedLimitForOllamaAndLlamaCpp() async throws {
        let ollamaBase = "http://127.0.0.1:11434"
        let llamaBase = "http://127.0.0.1:18080/v1"
        M82CatalogURLProtocol.router.reset([
            ollamaBase + "/api/tags": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8)),
            ollamaBase + "/api/ps": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":32768}]}"#.utf8)),
            llamaBase + "/models": (200, Data(#"{"data":[{"id":"local-test-9b"}]}"#.utf8)),
            "http://127.0.0.1:18080/props": (200, Data(#"{"model_alias":"local-test-9b","n_ctx_train":262144,"default_generation_settings":{"n_ctx":49152}}"#.utf8)),
        ])

        let option = NativeNamedModelOption(id: "local-test-9b", name: "local-test-9b")
        let ollamaRecord = NativeNamedModelConnection(
            id: UUID(),
            name: "Local Ollama",
            type: .ollama,
            baseURL: ollamaBase,
            models: [option],
            selectedModelID: option.id
        )
        let llamaRecord = NativeNamedModelConnection(
            id: UUID(),
            name: "Local llama.cpp",
            type: .openAICompatible,
            baseURL: llamaBase,
            models: [option],
            selectedModelID: option.id
        )
        let persistence = M82NamedPersistence(.init(
            records: [ollamaRecord, llamaRecord],
            defaultConnectionID: ollamaRecord.id,
            defaultModelID: option.id
        ))
        let named = NativeNamedModelConnectionStore(persistence: persistence, vault: M82NamedVault())
        let store = NativeModelConnectionStore(
            preferences: M82MemoryPreferences(),
            catalog: makeCatalogClient(),
            initialConnections: [],
            named: named
        )
        await store.load()

        _ = try await store.discoverNamedModels(
            id: ollamaRecord.id,
            type: .ollama,
            baseURL: ollamaBase,
            keyUpdate: .unchanged
        )
        let ollamaConfig = try store.namedConfiguration(
            connectionID: ollamaRecord.id,
            modelID: "local-test-9b",
            refreshNetwork: false
        )
        XCTAssertEqual(ollamaConfig.contextCapacity?.limit, 32_768,
                       "Named Ollama connection must use server-reported /api/ps context_length")
        XCTAssertEqual(ollamaConfig.contextCapacity?.provenance, .advertised)

        _ = try await store.discoverNamedModels(
            id: llamaRecord.id,
            type: .openAICompatible,
            baseURL: llamaBase,
            keyUpdate: .unchanged
        )
        let llamaConfig = try store.namedConfiguration(
            connectionID: llamaRecord.id,
            modelID: "local-test-9b",
            refreshNetwork: false
        )
        XCTAssertEqual(llamaConfig.contextCapacity?.limit, 49_152,
                       "Named llama.cpp connection must use active /props n_ctx")
        XCTAssertEqual(llamaConfig.contextCapacity?.provenance, .advertised)
    }

    func testQuietServerLimitRefreshReadsLoadedOllamaModelAfterFirstReplyAndDetectsTruncatedRequest() async throws {
        let base = "http://127.0.0.1:11434"
        // Before the first message, Ollama /api/ps lists no loaded models.
        M82CatalogURLProtocol.router.reset([
            base + "/api/tags": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8)),
            base + "/api/ps": (200, Data(#"{"models":[]}"#.utf8)),
        ])

        let option = NativeNamedModelOption(id: "local-test-9b", name: "local-test-9b")
        let record = NativeNamedModelConnection(
            id: UUID(),
            name: "Local Ollama",
            type: .ollama,
            baseURL: base,
            models: [option],
            selectedModelID: option.id
        )
        let named = NativeNamedModelConnectionStore(
            persistence: M82NamedPersistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: option.id)),
            vault: M82NamedVault()
        )
        let store = NativeModelConnectionStore(
            preferences: M82MemoryPreferences(),
            catalog: makeCatalogClient(),
            initialConnections: [],
            named: named
        )
        await store.load()

        let beforeLoad = await store.refreshNamedServerLimitQuietly(connectionID: record.id, modelID: "local-test-9b")
        XCTAssertNil(beforeLoad, "Before the model is loaded, /api/ps reports no active limit and quiet refresh must not fail")

        // After the first reply, Ollama /api/ps reports the loaded model's active context_length.
        M82CatalogURLProtocol.router.reset([
            base + "/api/tags": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8)),
            base + "/api/ps": (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":4096}]}"#.utf8)),
        ])

        let afterReply = await store.refreshNamedServerLimitQuietly(connectionID: record.id, modelID: "local-test-9b")
        XCTAssertEqual(afterReply, 4_096, "Quiet refresh after first reply must pick up Ollama /api/ps context_length")

        let config = try store.namedConfiguration(connectionID: record.id, modelID: "local-test-9b", refreshNetwork: false)
        XCTAssertEqual(config.contextCapacity?.limit, 4_096)
        XCTAssertEqual(config.contextCapacity?.provenance, .advertised)

        let notice = NativeModelContextCapacity.truncationNotice(
            sentEstimatedTokens: 9_600,
            reportedLimit: 4_096,
            modelName: "local-test-9b"
        )
        XCTAssertNotNil(notice, "Must show a quiet notice when reported limit is smaller than the sent request")
        XCTAssertTrue(notice?.contains("4,096") == true)
        XCTAssertTrue(notice?.contains("may have cut") == true)

        XCTAssertNil(
            NativeModelContextCapacity.truncationNotice(
                sentEstimatedTokens: 3_000,
                reportedLimit: 4_096,
                modelName: "local-test-9b"
            ),
            "Must not show a notice when the sent request fit within the reported limit"
        )
    }
}
