import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

private actor M88Persistence: NativeNamedModelPersisting {
    var document: NativeNamedModelDocument?
    init(_ document: NativeNamedModelDocument?) { self.document = document }
    func load() -> NativeNamedModelDocument? { document }
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}

private actor M88Vault: NativeNamedModelCredentialVault {
    var values: [NativeNamedModelKeyScope: String] = [:]
    func load(_ scope: NativeNamedModelKeyScope) -> String? { values[scope] }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) { values[scope] = value }
}

@MainActor private final class M88Preferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private final class M88URLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var hits: [(method: String, url: String, body: String)] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            var collected = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count > 0 { collected.append(buffer, count: count) } else { break }
            }
            stream.close()
            bodyData = collected
        }
        let bodyString = bodyData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        Self.hits.append((request.httpMethod ?? "GET", request.url?.absoluteString ?? "", bodyString))
        let (status, data) = Self.handler?(request) ?? (200, Data("{}".utf8))
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

actor M88ReadbackRuntime: LegacyPreparedTestRuntime {
    let readback: NativeOllamaContextReadback
    let estimatedInputTokens: Int

    init(requested: Int, active: Int, estimatedInput: Int) throws {
        readback = try .init(requestedTokens: requested, activeTokens: active)
        estimatedInputTokens = estimatedInput
    }

    nonisolated func prepareRun(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) throws -> NativePreparedRuntimeRun {
        let accounting = NativeRuntimeContextAccounting(requestID: request.requestID, policy: request.contextPolicy)
        if request.contextPolicy != nil {
            try accounting.record(settlement: .init(charges: [], cleanupConfirmed: true,
                                                    estimatedInputTokens: estimatedInputTokens))
        }
        try accounting.record(ollamaContext: readback)
        accounting.freeze()
        return .init(requestID: request.requestID, start: { [self] in events(for: request) },
                     cancel: {}, cleanup: { _ in .settled }, acknowledge: { true },
                     contextAccounting: { accounting.snapshot })
    }

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.delta("Done"))
            continuation.yield(.completed(text: "Done", finishReason: "stop", usage: nil))
            continuation.finish()
        }
    }
    func cancel(requestID: String) async {}
    func cleanup(requestID: String, mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState { .settled }
}

@MainActor final class NativeM88OllamaFixTests: XCTestCase {
    private let base = "http://127.0.0.1:11434"
    private let modelID = "local-test-9b"

    private func makeClient() -> NativeModelCatalogClient {
        NativeModelCatalogClient(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [M88URLProtocol.self]
            return config
        })
    }

    func testM88Point2LearnOllamaOwnContextAndNumCtxPriority() async throws {
        var loadedContext: Int?
        M88URLProtocol.hits = []
        M88URLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "GET" && path == "/api/ps" {
                let models = loadedContext.map { value in "[{" + "\"name\":\"local-test-9b\",\"model\":\"local-test-9b\",\"context_length\":" + String(value) + "}]" } ?? "[]"
                return (200, Data(("{\"models\":" + models + "}").utf8))
            }
            if req.httpMethod == "POST" && path == "/api/chat" {
                loadedContext = 32_768
                return (200, Data(#"{"model":"local-test-9b","message":{"role":"assistant","content":""},"done":true}"#.utf8))
            }
            return (404, Data())
        }
        let client = makeClient()
        let learned = await client.learnOllamaOwnContext(baseURL: base, apiKey: nil, modelID: modelID)
        XCTAssertEqual(learned, 32_768, "Must load once without options and read /api/ps")
        XCTAssertTrue(M88URLProtocol.hits.contains(where: { $0.method == "POST" && $0.url.hasSuffix("/api/chat") && !$0.body.contains("options") }),
                      "Probe load must call /api/chat without options")

        XCTAssertEqual(NativeModelContextCapacity.ollamaRequestedNumCtx(chatLimit: 12_000, modelLimit: 24_000, ollamaOwnLimit: 32_768, generalDefault: 65_536), 12_000)
        XCTAssertEqual(NativeModelContextCapacity.ollamaRequestedNumCtx(chatLimit: nil, modelLimit: 24_000, ollamaOwnLimit: 32_768, generalDefault: 65_536), 24_000)
        XCTAssertEqual(NativeModelContextCapacity.ollamaRequestedNumCtx(chatLimit: nil, modelLimit: nil, ollamaOwnLimit: 32_768, generalDefault: 8_192), 32_768,
                       "Never shrink Ollama's larger setting; general default counts only where server reports nothing")
        XCTAssertEqual(NativeModelContextCapacity.ollamaRequestedNumCtx(chatLimit: nil, modelLimit: nil, ollamaOwnLimit: 4_096, generalDefault: 8_192), 16_384,
                       "At least 16,384 when Ollama's own value is 4,096")
        XCTAssertEqual(NativeModelContextCapacity.ollamaRequestedNumCtx(chatLimit: nil, modelLimit: nil, ollamaOwnLimit: nil, generalDefault: 24_576), 24_576,
                       "General default counts when server reports nothing")
    }

    func testM88Point4PostAnswerPsSmallerThanAskedShowsQuietLineAndUsesRealNumber() async throws {
        let record = NativeNamedModelConnection(
            id: UUID(), name: "Local Ollama", type: .ollama, baseURL: base,
            models: [.init(id: modelID, name: modelID)], selectedModelID: modelID
        )
        M88URLProtocol.hits = []
        M88URLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/tags":
                return (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8))
            case "/api/ps":
                return (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":8192}]}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let named = NativeNamedModelConnectionStore(
            persistence: M88Persistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: modelID)),
            vault: M88Vault()
        )
        let store = NativeModelConnectionStore(
            preferences: M88Preferences(), catalog: makeClient(), initialConnections: [],
            named: named, namedReportedLimitsURL: nil
        )
        await store.load()
        let configuration = try store.namedConfiguration(connectionID: record.id, modelID: modelID, refreshNetwork: false)
        let runtime = try M88ReadbackRuntime(requested: 16_384, active: 8_192, estimatedInput: 650)
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: configuration.provider, configuration: { configuration })
        pane.quietNamedServerLimitRefresh = { connectionID, modelID in
            await store.refreshNamedServerLimitQuietly(connectionID: connectionID, modelID: modelID)
        }
        pane.draft = "Short question."
        XCTAssertTrue(pane.send(), pane.errorMessage ?? "send refused")
        for _ in 0..<400 where pane.serverTruncationNotice == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let notice = try XCTUnwrap(pane.serverTruncationNotice, "Must show one quiet line when Ollama gave 8,192 instead of asked 16,384")
        XCTAssertTrue(notice.contains("8,192"), notice)
        XCTAssertTrue(notice.contains("16,384"), notice)
        for _ in 0..<400 where store.namedReportedLimit(connectionID: record.id, modelID: modelID) == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.namedReportedLimit(connectionID: record.id, modelID: modelID), 8_192)
    }

    func testCachedFourThousandTokenOllamaCanSendAPromptThatFitsTheNativeWindow() async throws {
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: modelID, baseUrl: base)
        let configuration = NativeModelConfiguration(provider: provider,
            contextCapacity: .init(limit: 4_096, provenance: .advertised))
        let runtime = try M88ReadbackRuntime(requested: 16_384, active: 8_192, estimatedInput: 5_000)
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
                                       configuration: { configuration })
        pane.draft = String(repeating: "A sample note for the model. ", count: 600)
        XCTAssertTrue(pane.send(), pane.errorMessage ?? "the Swift preflight refused Send")
        for _ in 0..<400 where pane.serverTruncationNotice == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(pane.serverTruncationNotice, "the request must reach the prepared runtime and show its actual receipt")
    }

    func testM88Point5MemoryErrorMessageNamesSmallerLimitToTry() {
        let message = NativeContextLimitErrorPresentation.memoryFailureMessage(model: modelID, requestedTokens: 16_384)
        XCTAssertTrue(message.lowercased().contains("memory"), message)
        XCTAssertTrue(message.contains(modelID), message)
        XCTAssertTrue(message.contains("8,192"), "Should suggest a smaller limit like 8,192: \(message)")
        let larger = NativeContextLimitErrorPresentation.memoryFailureMessage(model: modelID, requestedTokens: 32_768)
        XCTAssertTrue(larger.contains("16,384"), larger)
    }

    func testM88Point7OllamaAutomaticRowText() {
        let ollamaText = NativeModelLimitCopy.rowSummary(
            userContext: nil, reportedContext: nil, serverLabel: "Ollama", generalDefault: nil, ollama: true
        )
        XCTAssertEqual(ollamaText, "Context: Automatic, 16,384 requested from Ollama")
        let otherText = NativeModelLimitCopy.rowSummary(
            userContext: nil, reportedContext: nil, serverLabel: "server", generalDefault: nil, ollama: false
        )
        XCTAssertEqual(otherText, "Context: Automatic, 16,384 assumed until the server reports a size")
    }

    func testM88Point8EngineRequestEstimateIncludesInstructionsAndTools() throws {
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama", modelId: modelID, baseUrl: base)
        let capacity = NativeModelContextCapacity(limit: 4_096, provenance: .advertised)
        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation, providerMaximumOutputTokens: 2_048)
        let request = try NativeRuntimeGenerateRequest(
            requestID: "m88-est",
            prompt: "Hi",
            history: [],
            provider: provider,
            timeout: .seconds(10),
            maximumOutputTokens: 2048,
            contextPolicy: try NativeRuntimeContextPolicy(resolution: resolution)
        )
        let refusal = NativeRuntimeError.runtimeFailure(code: "provider-context-exceeded", message: "test fixture",
            provider: try NativeProviderFailureDetails(httpStatus: 413, providerCode: nil))
        let message = NativeContextLimitErrorPresentation.message(for: request, engineEstimatedInputTokens: 9_600,
            error: refusal)
        XCTAssertEqual(message,
            "This message needs about 9,600 tokens. The limit for local-test-9b is 4,096 (reported by server).")
        XCTAssertEqual(NativeContextLimitErrorPresentation.message(for: request, error: refusal),
            "The model server rejected the context for local-test-9b. Fusion used a limit of 4,096 tokens (reported by server). Check the model’s context limit on the server.")
    }

    func testM88Point9ReportedLimitsHasNoKeyHashMode0600AndDropsOnKeyOrAddressChange() async throws {
        let key = "secret-test-key-m88-not-saved"
        let keyHashHex = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let keyHashBase64 = Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString()
        let rev1 = UUID()
        var record = NativeNamedModelConnection(
            id: UUID(), name: "Local Ollama", type: .ollama, baseURL: base,
            models: [.init(id: modelID, name: modelID)], selectedModelID: modelID,
            credentialRevision: rev1
        )
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("m88-limits-\(UUID().uuidString)", isDirectory: true)
        let sidecar = dir.appendingPathComponent("reported-limits.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        M88URLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/tags":
                return (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8))
            case "/api/ps":
                return (200, Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":16384}]}"#.utf8))
            default:
                return (404, Data())
            }
        }
        let vault = M88Vault()
        await vault.save(key, for: .init(connectionID: record.id, endpoint: base, revision: rev1))
        let persistence = M88Persistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: modelID))
        let named = NativeNamedModelConnectionStore(persistence: persistence, vault: vault)
        let store = NativeModelConnectionStore(preferences: M88Preferences(), catalog: makeClient(), initialConnections: [],
                                               named: named, namedReportedLimitsURL: sidecar)
        await store.load()
        _ = await store.refreshNamedServerLimitQuietly(connectionID: record.id, modelID: modelID)

        let raw = try String(contentsOf: sidecar, encoding: .utf8)
        XCTAssertFalse(raw.contains("credentialFingerprint"), "Must not write credentialFingerprint")
        XCTAssertFalse(raw.contains(key), "Must not write API key")
        XCTAssertFalse(raw.contains(keyHashHex), "Must not write SHA-256 hex of key")
        XCTAssertFalse(raw.contains(keyHashBase64), "Must not write SHA-256 base64 of key")
        let attrs = try FileManager.default.attributesOfItem(atPath: sidecar.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600, "reported-limits.json must be mode 0600")

        // Changing API key (new credentialRevision) drops the cached entry on load.
        record.credentialRevision = UUID()
        let persistenceKeyChanged = M88Persistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: modelID))
        let namedKeyChanged = NativeNamedModelConnectionStore(persistence: persistenceKeyChanged, vault: vault)
        let storeKeyChanged = NativeModelConnectionStore(preferences: M88Preferences(), catalog: makeClient(), initialConnections: [],
                                                         named: namedKeyChanged, namedReportedLimitsURL: sidecar)
        await storeKeyChanged.load()
        XCTAssertNil(storeKeyChanged.namedReportedLimit(connectionID: record.id, modelID: modelID),
                     "Changing API key must drop the saved reported limit")
    }

    func testOllamaReadbackOnlyFollowsTheSameConnectionModelAndCredential() async throws {
        let otherModel = "another-test-model"
        let record = NativeNamedModelConnection(id: UUID(), name: "Local Ollama", type: .ollama,
            baseURL: base, models: [.init(id: modelID, name: modelID), .init(id: otherModel, name: otherModel)],
            selectedModelID: modelID)
        let named = NativeNamedModelConnectionStore(
            persistence: M88Persistence(.init(records: [record], defaultConnectionID: record.id, defaultModelID: modelID)),
            vault: M88Vault()
        )
        let store = NativeModelConnectionStore(preferences: M88Preferences(), catalog: makeClient(),
            initialConnections: [], named: named)
        await store.load()
        let configuration = try store.namedConfiguration(connectionID: record.id, modelID: modelID, refreshNetwork: false)
        let request = try NativeRuntimeGenerateRequest(requestID: "readback-first", prompt: "Hello", history: [],
            provider: configuration.provider, timeout: .seconds(10), maximumOutputTokens: 2_048, apiKey: configuration.apiKey)
        let receipt = try NativeOllamaContextReadback(requestedTokens: 16_384, activeTokens: 8_192)
        store.rememberOllamaReadback(receipt, request: request)

        let next = try store.namedConfiguration(connectionID: record.id, modelID: modelID, refreshNetwork: false)
        XCTAssertEqual(next.provider.ollamaPreviousContext, receipt)
        let other = try store.namedConfiguration(connectionID: record.id, modelID: otherModel, refreshNetwork: false)
        XCTAssertNil(other.provider.ollamaPreviousContext)
        try await named.edit(id: record.id, name: record.name, type: record.type, baseURL: record.baseURL,
            models: record.models, keyUpdate: .replace("fixture-new-key"))
        store.rememberOllamaReadback(receipt, request: request)
        let rotated = try store.namedConfiguration(connectionID: record.id, modelID: modelID, refreshNetwork: false)
        XCTAssertNil(rotated.provider.ollamaPreviousContext)
    }

    func testReportedLimitIsRemovedBeforeKeyEditReturnsAndLateRefreshCannotRestoreIt() async throws {
        let firstRevision = UUID()
        let record = NativeNamedModelConnection(
            id: UUID(), name: "Local Ollama", type: .ollama, baseURL: base,
            models: [.init(id: modelID, name: modelID)], selectedModelID: modelID,
            credentialRevision: firstRevision
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("m88-edit-ordering-\(UUID())", isDirectory: true)
        let sidecar = directory.appendingPathComponent("reported-limits.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let tags = Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b"}]}"#.utf8)
        let reported = Data(#"{"models":[{"name":"local-test-9b","model":"local-test-9b","context_length":8192}]}"#.utf8)
        M88URLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/tags": return (200, tags)
            case "/api/ps": return (200, reported)
            default: return (404, Data())
            }
        }
        let vault = M88Vault()
        await vault.save("fixture-old-key", for: .init(
            connectionID: record.id, endpoint: base, revision: firstRevision
        ))
        let named = NativeNamedModelConnectionStore(
            persistence: M88Persistence(.init(
                records: [record], defaultConnectionID: record.id, defaultModelID: modelID
            )), vault: vault
        )
        let store = NativeModelConnectionStore(
            preferences: M88Preferences(), catalog: makeClient(), initialConnections: [],
            named: named, namedReportedLimitsURL: sidecar
        )
        await store.load()
        let initial = await store.refreshNamedServerLimitQuietly(connectionID: record.id, modelID: modelID)
        XCTAssertEqual(initial, 8_192)

        let responseEntered = expectation(description: "Old-credential ps response is held")
        let releaseResponse = DispatchSemaphore(value: 0)
        defer {
            releaseResponse.signal()
            M88URLProtocol.handler = nil
        }
        M88URLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/tags": return (200, tags)
            case "/api/ps":
                responseEntered.fulfill()
                // Bounded fixture-only hold on the URLProtocol callback thread.
                _ = releaseResponse.wait(timeout: .now() + 5)
                return (200, reported)
            default: return (404, Data())
            }
        }
        let pending = Task { @MainActor in
            await store.refreshNamedServerLimitQuietly(connectionID: record.id, modelID: modelID)
        }
        await fulfillment(of: [responseEntered], timeout: 2)
        try await named.edit(
            id: record.id, name: record.name, type: record.type, baseURL: record.baseURL,
            models: record.models, keyUpdate: .replace("fixture-new-key")
        )
        XCTAssertNil(store.namedReportedLimit(connectionID: record.id, modelID: modelID))
        let savedAfterEdit = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [[String: Any]]
        )
        XCTAssertTrue(savedAfterEdit.isEmpty, "The persisted limit must be gone before a successful settings edit returns")

        releaseResponse.signal()
        let staleResult = await pending.value
        XCTAssertNil(staleResult, "An old credential revision must not deliver a post-edit notice or accepted limit")
        XCTAssertNil(store.namedReportedLimit(connectionID: record.id, modelID: modelID))
        let savedAfterLateReturn = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [[String: Any]]
        )
        XCTAssertTrue(savedAfterLateReturn.isEmpty, "The old refresh must not restore an invalidated entry")
    }
}
