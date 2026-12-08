import Foundation
import XCTest
@testable import FusionMac

private final class ContextCatalogURLProtocol: URLProtocol, @unchecked Sendable {
    enum Scenario: Sendable {
        case response(Int, [String: String], [Data])
        case failure(Int)
        case hang
    }
    final class State: @unchecked Sendable {
        let lock = NSLock()
        var scenario: Scenario = .hang
        var requests: [URLRequest] = []
        func reset(_ scenario: Scenario) {
            lock.lock()
            defer { lock.unlock() }
            self.scenario = scenario
            requests = []
        }
        func capture(_ request: URLRequest) -> Scenario {
            lock.lock()
            defer { lock.unlock() }
            requests.append(request)
            return scenario
        }
        func snapshot() -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return requests
        }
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
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: code, userInfo: nil))
        case .hang:
            break
        }
    }
    override func stopLoading() {}
}

@MainActor private final class ContextTestPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private final class ContextTestKeychain: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func write(_ data: Data, account: String) throws { lock.lock(); defer { lock.unlock() }; values[account] = data }
    func read(account: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return values[account] }
    func remove(account: String) throws { lock.lock(); defer { lock.unlock() }; values.removeValue(forKey: account) }
}

private actor ContextTestClaudeClient: NativeClaudeAccountConnecting {
    nonisolated var supportsWorkspaceReads: Bool { true }
    nonisolated var supportsWorkspaceMutations: Bool { true }
    nonisolated var supportsWorkspaceCommands: Bool { true }
    func generateWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding, onEvent: @escaping @Sendable (NativeRuntimeEvent) throws -> Void) async throws {}
    func cancelWorkspace(requestID: String) async {}
    func reserveWorkspace(_ request: NativeRuntimeGenerateRequest, binding: NativeSubscriptionRunBinding) async throws -> NativeClaudeWorkspaceReservation {
        throw NativeClaudeAccountError.invalidRequest
    }
    func readAccount() async throws -> NativeClaudeAccountSummary? {
        .init(authMethod: "claude.ai", subscriptionType: "pro")
    }
    func models() async throws -> [NativeClaudeModel] {
        [.init(id: "claude-sonnet", displayName: "Claude Sonnet")]
    }
    func login(subscription: Bool, onChallenge: @escaping @Sendable (NativeClaudeLoginChallenge) async -> Void) async throws {}
    func submitAuthorizationCode(_ value: String, loginID: UUID) async throws {}
    func generateText(_ request: NativeRuntimeGenerateRequest, onEvent: @escaping @Sendable (NativeRuntimeEvent) async throws -> Void) async throws {}
    func cancelText(requestID: String) async {}
    func reserveText(_ request: NativeRuntimeGenerateRequest) async throws -> NativeClaudePreparedTextReservation {
        throw NativeClaudeAccountError.invalidRequest
    }
    func disconnect() async -> Bool { true }
    func disconnectState() async -> NativeRuntimeCleanupState { .pending }
    func observeDisconnectCleanup() async -> NativeRuntimeCleanupState { .pending }
}

final class NativeModelContextCapacityTests: XCTestCase {
    private func catalogClient() -> NativeModelCatalogClient {
        NativeModelCatalogClient(configuration: {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ContextCatalogURLProtocol.self]
            return config
        })
    }

    // MARK: - 1. Backwards Compatibility

    func testDecodingLegacySavedConnectionWithoutContextFieldsUsesFallback() throws {
        // Legacy JSON without customContextLimit or advertisedContextLimit
        let legacyJSON = """
        {
            "kind": "litellm",
            "baseURL": "http://127.0.0.1:31031/v1",
            "modelID": "SP-qwen3.8:27b"
        }
        """
        let connection = try JSONDecoder().decode(NativeModelConnection.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(connection.kind, .litellm)
        XCTAssertEqual(connection.baseURL, "http://127.0.0.1:31031/v1")
        XCTAssertEqual(connection.modelID, "SP-qwen3.8:27b")
        XCTAssertNil(connection.customContextLimit)
        XCTAssertNil(connection.advertisedContextLimit)
        XCTAssertEqual(connection.contextCapacity.limit, 16_384)
        XCTAssertEqual(connection.contextCapacity.provenance, .fallback)
    }

    func testEncodingPreservesManualLimitButRequiresFreshDiscoveryForAdvertisement() throws {
        let original = NativeModelConnection(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000/v1",
            modelID: "test-model",
            customContextLimit: 32_768,
            advertisedContextLimit: 65_536
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(NativeModelConnection.self, from: data)
        XCTAssertEqual(decoded.customContextLimit, 32_768)
        XCTAssertNil(decoded.advertisedContextLimit)
        XCTAssertEqual(decoded.contextCapacity.limit, 32_768)
        XCTAssertEqual(decoded.contextCapacity.provenance, .manual)
    }

    func testQwenManualLimitKeepsUnavailableMetadataDistinctFromMeasuredServerLimit() throws {
        let capacity = NativeModelContextCapacity.resolve(manual: 32_768, advertised: nil)

        XCTAssertEqual(capacity.limit, 32_768)
        XCTAssertEqual(capacity.provenance, .manual)
        XCTAssertEqual(capacity.advertisedMetadataAvailability, .unavailable)
        XCTAssertFalse(capacity.isMeasuredServerLimit)

        let policy = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
        XCTAssertEqual(policy.capacity, capacity)
        XCTAssertEqual(policy.capacity.advertisedMetadataAvailability, .unavailable)
        XCTAssertFalse(policy.capacity.isMeasuredServerLimit)
    }

    func testLegacyCapacityDecodingConservativelyMarksMetadataUnavailable() throws {
        let legacy = Data(#"{"limit":32768,"provenance":"manual"}"#.utf8)
        let capacity = try JSONDecoder().decode(NativeModelContextCapacity.self, from: legacy)

        XCTAssertEqual(capacity.limit, 32_768)
        XCTAssertEqual(capacity.provenance, .manual)
        XCTAssertEqual(capacity.advertisedMetadataAvailability, .unavailable)
        XCTAssertFalse(capacity.isMeasuredServerLimit)
    }

    func testAdvertisedAndFallbackSourcesRetainMetadataAvailabilityWithoutClaimingMeasurement() {
        let advertised = NativeModelContextCapacity.resolve(manual: nil, advertised: 65_536)
        XCTAssertEqual(advertised.provenance, .advertised)
        XCTAssertEqual(advertised.advertisedMetadataAvailability, .available)
        XCTAssertFalse(advertised.isMeasuredServerLimit)

        let fallback = NativeModelContextCapacity.resolve(manual: nil, advertised: nil)
        XCTAssertEqual(fallback.limit, NativeModelContextCapacity.fallbackLimit)
        XCTAssertEqual(fallback.provenance, .fallback)
        XCTAssertEqual(fallback.advertisedMetadataAvailability, .unavailable)
        XCTAssertFalse(fallback.isMeasuredServerLimit)
    }

    // MARK: - 2. Validation Bounds

    func testValidationRejectsOutOfRangeOrMalformedValues() {
        XCTAssertTrue(NativeModelEndpoint.validContextLimit(1_000))
        XCTAssertTrue(NativeModelEndpoint.validContextLimit(16_384))
        XCTAssertTrue(NativeModelEndpoint.validContextLimit(32_768))
        XCTAssertTrue(NativeModelEndpoint.validContextLimit(2_000_000))

        XCTAssertFalse(NativeModelEndpoint.validContextLimit(0))
        XCTAssertFalse(NativeModelEndpoint.validContextLimit(-1))
        XCTAssertFalse(NativeModelEndpoint.validContextLimit(-16_384))
        XCTAssertFalse(NativeModelEndpoint.validContextLimit(999))
        XCTAssertFalse(NativeModelEndpoint.validContextLimit(2_000_001))
        XCTAssertFalse(NativeModelEndpoint.validContextLimit(Int.max))
        XCTAssertFalse(NativeModelEndpoint.validContextLimit(Int.min))
    }

    func testUserTextParsingAcceptsValidAndRejectsMalformed() throws {
        XCTAssertNil(try NativeModelEndpoint.parseUserContextLimit("").get())
        XCTAssertNil(try NativeModelEndpoint.parseUserContextLimit("   ").get())

        XCTAssertEqual(try NativeModelEndpoint.parseUserContextLimit("1000").get(), 1_000)
        XCTAssertEqual(try NativeModelEndpoint.parseUserContextLimit("  32768  ").get(), 32_768)
        XCTAssertEqual(try NativeModelEndpoint.parseUserContextLimit("2000000").get(), 2_000_000)

        for invalid in ["0", "-1", "999", "2000001", "abc", "32k", "32.5", "true", "10000000000000000000000000000000"] {
            switch NativeModelEndpoint.parseUserContextLimit(invalid) {
            case .success(let val):
                XCTFail("Expected failure for \(invalid), got \(String(describing: val))")
            case .failure(let error):
                XCTAssertEqual(error, .invalidContextLimit)
            }
        }
    }

    // MARK: - 3. Store Save, Reload, and Model Switching Isolation

    @MainActor
    func testStoreSavesAndReloadsManualAndAdvertisedLimits() async throws {
        let prefs = ContextTestPreferences()
        let vault = KeychainNativeModelCredentialVault(backend: ContextTestKeychain())
        let store = NativeModelConnectionStore(preferences: prefs, vault: vault)
        await store.load()

        try await store.save(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000",
            modelID: "deepseek-coder",
            customContextLimit: 65_536,
            advertisedContextLimit: 131_072,
            apiKeyUpdate: .unchanged
        )

        let config = try store.configuration()
        XCTAssertEqual(config.contextCapacity?.limit, 65_536)
        XCTAssertEqual(config.contextCapacity?.provenance, .manual)

        // Reload fresh store from same preferences
        let fresh = NativeModelConnectionStore(preferences: prefs, vault: vault)
        await fresh.load()
        let reloadedConfig = try fresh.configuration()
        XCTAssertEqual(reloadedConfig.contextCapacity?.limit, 65_536)
        XCTAssertEqual(reloadedConfig.contextCapacity?.provenance, .manual)
    }

    @MainActor
    func testSwitchingModelResetsContextLimitsPreventingSilentCarryover() async throws {
        let prefs = ContextTestPreferences()
        let vault = KeychainNativeModelCredentialVault(backend: ContextTestKeychain())
        let store = NativeModelConnectionStore(preferences: prefs, vault: vault)
        await store.load()

        try await store.save(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000",
            modelID: "first-model",
            customContextLimit: 32_768,
            advertisedContextLimit: 65_536,
            apiKeyUpdate: .unchanged
        )
        XCTAssertEqual(try store.configuration().contextCapacity?.limit, 32_768)
        XCTAssertEqual(try store.configuration().contextCapacity?.provenance, .manual)

        // Select a different model
        try await store.selectModel("second-model", for: .litellm)
        let updated = try store.configuration()
        XCTAssertEqual(updated.provider.modelId, "second-model")
        // Must NOT silently carry over the 32k manual limit or 65k advertised limit
        XCTAssertEqual(updated.contextCapacity?.limit, 16_384)
        XCTAssertEqual(updated.contextCapacity?.provenance, .fallback)

        // Selecting same model retains existing limit
        try await store.save(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000",
            modelID: "second-model",
            customContextLimit: 65_536,
            advertisedContextLimit: nil,
            apiKeyUpdate: .unchanged
        )
        try await store.selectModel("second-model", for: .litellm)
        XCTAssertEqual(try store.configuration().contextCapacity?.limit, 65_536)
    }

    // MARK: - 4. Advertised Metadata Discovery & Conflict Rules

    func testCatalogRejectsCanonicalAliasRowsWithoutMergingTheirMetadata() throws {
        let nfc = "Caf\u{e9}", nfd = "Cafe\u{301}"
        for kind in [NativeLocalProviderKind.litellm, .ollama] {
            let root = kind == .ollama ? "models" : "data", key = kind == .ollama ? "name" : "id"
            for ids in [[nfc, nfd], [nfd, nfc]] {
                let data = try JSONSerialization.data(withJSONObject: [root: ids.map { [key: $0, "context_length": 131_072] }])
                XCTAssertThrowsError(try NativeModelCatalogClient.parseEntries(data, kind: kind)) {
                    XCTAssertEqual($0 as? NativeModelConnectionError, .invalidResponse)
                }
            }
            let single = try JSONSerialization.data(withJSONObject: [root: [[key: nfd]]])
            XCTAssertEqual(Data(try XCTUnwrap(NativeModelCatalogClient.parseEntries(single, kind: kind).first).id.utf8), Data(nfd.utf8))
        }
    }

    func testDiscoveredModelParsesAllowlistedContextFields() throws {
        let json = """
        {
            "data": [
                {"id": "model-length", "context_length": 32768},
                {"id": "model-window", "context_window": 65536},
                {"id": "model-maxlen", "max_model_len": 131072},
                {"id": "model-tokens", "max_input_tokens": 8192}
            ]
        }
        """
        let models = try NativeModelCatalogClient.parseEntries(Data(json.utf8), kind: .litellm)
        XCTAssertEqual(models.count, 4)
        let map = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0.contextLimit) })
        XCTAssertEqual(map["model-length"], 32_768)
        XCTAssertEqual(map["model-window"], 65_536)
        XCTAssertEqual(map["model-maxlen"], 131_072)
        XCTAssertEqual(map["model-tokens"], 8_192)
    }

    func testConflictingAdvertisedFieldsSelectConservativeMinimum() throws {
        // When multiple recognized keys are present, choose the minimum
        let json = """
        {
            "data": [
                {
                    "id": "conflicting-model",
                    "context_window": 65536,
                    "max_input_tokens": 32768,
                    "context_length": 131072
                }
            ]
        }
        """
        let models = try NativeModelCatalogClient.parseEntries(Data(json.utf8), kind: .litellm)
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models[0].id, "conflicting-model")
        XCTAssertEqual(models[0].contextLimit, 32_768)
    }

    func testMalformedOrUntrustworthyContextFieldsAreDiscarded() throws {
        // String values, floats, booleans, negatives, and out-of-bounds numbers must yield nil
        let cases: [String] = [
            "{\"id\": \"m1\", \"context_length\": \"32768\"}",
            "{\"id\": \"m2\", \"context_length\": 32768.5}",
            "{\"id\": \"m3\", \"context_length\": true}",
            "{\"id\": \"m4\", \"context_length\": false}",
            "{\"id\": \"m5\", \"context_length\": -100}",
            "{\"id\": \"m6\", \"context_length\": 500}", // < 1,000
            "{\"id\": \"m7\", \"context_length\": 5000000}", // > 2,000,000
            "{\"id\": \"m8\", \"context_length\": [32768]}",
            "{\"id\": \"m9\", \"context_length\": {\"len\": 32768}}"
        ]

        for caseString in cases {
            let json = "{\"data\": [\(caseString)]}"
            let models = try NativeModelCatalogClient.parseEntries(Data(json.utf8), kind: .litellm)
            XCTAssertEqual(models.count, 1)
            XCTAssertNil(models[0].contextLimit, "Expected nil contextLimit for payload: \(caseString)")
        }
    }

    // MARK: - 5. Duplicate Model Rows Invalidation Rules

    func testDuplicateModelRowsInvalidateAdvertisedCapacityOnAnyMalformedRow() throws {
        // 1. Valid row followed by malformed row -> model discoverable, contextLimit must be nil
        let validThenMalformed = """
        {
            "data": [
                {"id": "dup-a", "context_length": 32768},
                {"id": "dup-a", "context_length": "invalid-string"}
            ]
        }
        """
        let r1 = try NativeModelCatalogClient.parseEntries(Data(validThenMalformed.utf8), kind: .litellm)
        XCTAssertEqual(r1.count, 1)
        XCTAssertEqual(r1[0].id, "dup-a")
        XCTAssertNil(r1[0].contextLimit, "Valid followed by malformed must invalidate contextLimit to nil")

        // 2. Malformed row followed by valid row -> model discoverable, contextLimit must be nil
        let malformedThenValid = """
        {
            "data": [
                {"id": "dup-b", "context_length": true},
                {"id": "dup-b", "context_length": 65536}
            ]
        }
        """
        let r2 = try NativeModelCatalogClient.parseEntries(Data(malformedThenValid.utf8), kind: .litellm)
        XCTAssertEqual(r2.count, 1)
        XCTAssertEqual(r2[0].id, "dup-b")
        XCTAssertNil(r2[0].contextLimit, "Malformed followed by valid must invalidate contextLimit to nil")

        // 3. Multiple valid conflicting values -> conservative minimum
        let multipleValid = """
        {
            "data": [
                {"id": "dup-c", "context_length": 65536},
                {"id": "dup-c", "context_length": 32768}
            ]
        }
        """
        let r3 = try NativeModelCatalogClient.parseEntries(Data(multipleValid.utf8), kind: .litellm)
        XCTAssertEqual(r3.count, 1)
        XCTAssertEqual(r3[0].id, "dup-c")
        XCTAssertEqual(r3[0].contextLimit, 32_768)

        // 4. Absent metadata plus valid metadata (order 1: absent then valid)
        let absentThenValid = """
        {
            "data": [
                {"id": "dup-d"},
                {"id": "dup-d", "context_window": 131072}
            ]
        }
        """
        let r4 = try NativeModelCatalogClient.parseEntries(Data(absentThenValid.utf8), kind: .litellm)
        XCTAssertEqual(r4.count, 1)
        XCTAssertEqual(r4[0].id, "dup-d")
        XCTAssertEqual(r4[0].contextLimit, 131_072)

        // 5. Valid metadata plus absent metadata (order 2: valid then absent)
        let validThenAbsent = """
        {
            "data": [
                {"id": "dup-e", "max_model_len": 65536},
                {"id": "dup-e"}
            ]
        }
        """
        let r5 = try NativeModelCatalogClient.parseEntries(Data(validThenAbsent.utf8), kind: .litellm)
        XCTAssertEqual(r5.count, 1)
        XCTAssertEqual(r5[0].id, "dup-e")
        XCTAssertEqual(r5[0].contextLimit, 65_536)

        // 6. Test various malformed types across duplicate rows
        let malformedTypes: [(String, String)] = [
            ("boolean", "{\"id\": \"m\", \"context_length\": false}"),
            ("float", "{\"id\": \"m\", \"context_length\": 32768.5}"),
            ("negative", "{\"id\": \"m\", \"context_length\": -500}"),
            ("oversized", "{\"id\": \"m\", \"context_length\": 5000000}"),
            ("undersized", "{\"id\": \"m\", \"context_length\": 500}")
        ]
        for (desc, malformedRow) in malformedTypes {
            let json = """
            {
                "data": [
                    {"id": "m", "context_length": 32768},
                    \(malformedRow)
                ]
            }
            """
            let res = try NativeModelCatalogClient.parseEntries(Data(json.utf8), kind: .litellm)
            XCTAssertEqual(res.count, 1)
            XCTAssertNil(res[0].contextLimit, "Malformed type \(desc) must invalidate duplicate row")
        }
    }

    // MARK: - 6. Numeric Contract and Bounds

    func testNumericContractIntegralDecimalsExponentsAndWrapping() throws {
        // Documented behavior: integral decimal and scientific notations representing exact whole numbers
        // in [1_000, 2_000_000] are safely accepted.
        let jsonAccepted = """
        {
            "data": [
                {"id": "decimal", "context_length": 32768.0},
                {"id": "exponent", "context_window": 3.2768e4},
                {"id": "lower-bound", "max_model_len": 1000.0},
                {"id": "upper-bound", "max_input_tokens": 2000000.0}
            ]
        }
        """
        let models = try NativeModelCatalogClient.parseEntries(Data(jsonAccepted.utf8), kind: .litellm)
        let map = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0.contextLimit) })
        XCTAssertEqual(map["decimal"], 32_768)
        XCTAssertEqual(map["exponent"], 32_768)
        XCTAssertEqual(map["lower-bound"], 1_000)
        XCTAssertEqual(map["upper-bound"], 2_000_000)

        // Non-integral, fractional, and out-of-bounds representations are strictly rejected
        // and cannot wrap through NSNumber.int64Value.
        let jsonRejected = """
        {
            "data": [
                {"id": "fractional-1", "context_length": 32768.5},
                {"id": "fractional-2", "context_length": 1.5},
                {"id": "fractional-3", "context_length": 1000.1},
                {"id": "huge-pos", "context_length": 1e30},
                {"id": "huge-neg", "context_length": -1e30},
                {"id": "extreme-overflow", "context_length": 1e100},
                {"id": "extreme-underflow", "context_length": -1e100}
            ]
        }
        """
        let rejectedModels = try NativeModelCatalogClient.parseEntries(Data(jsonRejected.utf8), kind: .litellm)
        for m in rejectedModels {
            XCTAssertNil(m.contextLimit, "Expected nil contextLimit for \(m.id)")
        }

        // Direct function verification preventing integer wrapping
        XCTAssertNil(NativeModelCatalogClient.parseAdvertisedContextLimit(Double.greatestFiniteMagnitude))
        XCTAssertNil(NativeModelCatalogClient.parseAdvertisedContextLimit(-Double.greatestFiniteMagnitude))
        XCTAssertNil(NativeModelCatalogClient.parseAdvertisedContextLimit(Double.nan))
        XCTAssertNil(NativeModelCatalogClient.parseAdvertisedContextLimit(Double.infinity))
        XCTAssertNil(NativeModelCatalogClient.parseAdvertisedContextLimit(Int64.max))
        XCTAssertNil(NativeModelCatalogClient.parseAdvertisedContextLimit(Int64.min))
    }

    func testOllamaDiscoveryTagsReturnsNilContextLimitWithoutShowRequests() async throws {
        let tagsJSON = """
        {
            "models": [
                {"name": "llama3.2:latest"},
                {"name": "qwen2.5:latest"}
            ]
        }
        """
        ContextCatalogURLProtocol.state.reset(.response(200, [:], [Data(tagsJSON.utf8)]))
        let client = catalogClient()
        let discovered = try await client.discoveredModels(kind: .ollama, baseURL: "http://127.0.0.1:11434", apiKey: nil)

        XCTAssertEqual(discovered.map(\.id), ["llama3.2:latest", "qwen2.5:latest"])
        XCTAssertTrue(discovered.allSatisfy { $0.contextLimit == nil })

        // Verify only a single request was made (to /api/tags), NO /api/show requests
        let requests = ContextCatalogURLProtocol.state.snapshot()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.url?.path, "/api/tags")
    }

    // MARK: - 7. Configuration Propagation and Subscription Invariance

    func testConfigurationPropagatesCapacityAndProvenanceAccurately() {
        // Manual override takes precedence over advertised
        let manualConn = NativeModelConnection(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000/v1",
            modelID: "m",
            customContextLimit: 32_768,
            advertisedContextLimit: 65_536
        )
        let configManual = NativeModelConfiguration(
            provider: manualConn.provider,
            apiKey: nil,
            contextCapacity: manualConn.contextCapacity
        )
        XCTAssertEqual(configManual.contextCapacity?.limit, 32_768)
        XCTAssertEqual(configManual.contextCapacity?.provenance, .manual)

        // A raw integer cannot mint advertised authority. The successful catalog
        // route is covered by NativeQwenContextCapacityProvenanceTests.
        let advertisedConn = NativeModelConnection(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000/v1",
            modelID: "SP-qwen3.8:27b",
            customContextLimit: nil,
            advertisedContextLimit: 65_536
        )
        let configAdvertised = NativeModelConfiguration(
            provider: advertisedConn.provider,
            apiKey: nil,
            contextCapacity: advertisedConn.contextCapacity
        )
        XCTAssertEqual(configAdvertised.contextCapacity?.limit, 16_384)
        XCTAssertEqual(configAdvertised.contextCapacity?.provenance, .fallback)

        let untrustedAdvertised = NativeModelConnection(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000/v1",
            modelID: "m",
            advertisedContextLimit: 65_536
        )
        XCTAssertEqual(untrustedAdvertised.contextCapacity.limit, 16_384)
        XCTAssertEqual(untrustedAdvertised.contextCapacity.provenance, .fallback)

        // Fallback is used when both are absent
        let fallbackConn = NativeModelConnection(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000/v1",
            modelID: "m",
            customContextLimit: nil,
            advertisedContextLimit: nil
        )
        let configFallback = NativeModelConfiguration(
            provider: fallbackConn.provider,
            apiKey: nil,
            contextCapacity: fallbackConn.contextCapacity
        )
        XCTAssertEqual(configFallback.contextCapacity?.limit, 16_384)
        XCTAssertEqual(configFallback.contextCapacity?.provenance, .fallback)
    }

    func testSubscriptionConfigurationsNeverInheritLocalContextCapacity() {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue, modelId: "default", baseUrl: "")
            let passedCapacity = NativeModelContextCapacity(limit: 65_536, provenance: .manual)

            let config = NativeModelConfiguration(
                provider: provider,
                apiKey: nil,
                contextCapacity: passedCapacity
            )

            // Subscription providers MUST always have nil contextCapacity
            XCTAssertNil(config.contextCapacity, "Subscription provider \(kind) must not have contextCapacity")
        }
    }

    // MARK: - 8. Production WorkspaceStore Composition Regression

    @MainActor
    func testProductionWorkspaceStorePreservesLocalContextCapacity() async throws {
        let suiteName = "fusion-workspace-context-\(UUID())"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = ContextTestPreferences()
        let vault = KeychainNativeModelCredentialVault(backend: ContextTestKeychain())
        let local = NativeModelConnectionStore(preferences: prefs, vault: vault)
        await local.load()

        // 1. Save local LiteLLM model with manual capacity override
        try await local.save(
            kind: .litellm,
            baseURL: "http://127.0.0.1:31031/v1",
            modelID: "SP-qwen3.8:27b",
            customContextLimit: 65_536,
            advertisedContextLimit: 131_072,
            apiKeyUpdate: .unchanged
        )

        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        try selection.selectProvider(.litellm)
        try selection.selectModel("SP-qwen3.8:27b", local: local)

        let workspace = WorkspaceStore()
        let chatFixture = try await PerChatSelectionFixture.make()
        workspace.bindChatLibrary(chatFixture.library)
        try selection.initializeLibrary(chatFixture.library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        try XCTUnwrap(workspace.chatStore(for: paneID)).select(threadID: chatFixture.a)
        let chatKey = chatFixture.key(chatFixture.a)
        let codex = NativeCodexSubscriptionStore(factory: { FakeAccountClient(existing: true) }, openBrowser: { _ in false })
        codex.reconnectSavedAccount()
        for _ in 0..<50 {
            if codex.isConnected && codex.hasLoadedModels && !codex.loadingModels { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(codex.isConnected && codex.hasLoadedModels && !codex.loadingModels)
        XCTAssertEqual(codex.models.map(\.id), ["fixture-model"])

        let claude = NativeClaudeSubscriptionStore(factory: { ContextTestClaudeClient() }, openBrowser: { _ in false })
        claude.reconnectSavedAccount()
        for _ in 0..<50 {
            if claude.isConnected && claude.hasLoadedModels && !claude.loadingModels { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(claude.isConnected && claude.hasLoadedModels && !claude.loadingModels)
        XCTAssertEqual(claude.models.map(\.id), ["claude-sonnet"])

        // 2. Bind through the real WorkspaceStore path
        workspace.bindChatModels(selection, local: local, codex: codex, claude: claude)

        // 3. Verify local configuration retains resolved capacity & provenance
        let localConfig = try workspace.currentChatConfiguration()
        XCTAssertEqual(localConfig.provider.kind, .litellm)
        XCTAssertEqual(localConfig.contextCapacity?.limit, 65_536)
        XCTAssertEqual(localConfig.contextCapacity?.provenance, .manual)

        // 4. Selection and request validation must use the same connected-account catalogs.
        try selection.updateCatalog(codex.models.map { .init(id: $0.id, displayName: $0.displayName) }, for: .codex)
        try selection.updateCatalog(claude.models.map { .init(id: $0.id, displayName: $0.displayName) }, for: .claude)

        // 5. Switch to Codex: verify subscription configuration receives nil contextCapacity
        try selection.selectProvider(.codex, for: chatKey)
        try selection.selectModel("fixture-model", local: local, chat: chatKey)
        let codexWorkspaceConfig = try workspace.currentChatConfiguration()
        XCTAssertEqual(codexWorkspaceConfig.provider.kind, .codex)
        XCTAssertNil(codexWorkspaceConfig.contextCapacity, "Codex configuration must receive nil contextCapacity")

        // 6. Switch to Claude: verify subscription configuration receives nil contextCapacity
        try selection.selectProvider(.claude, for: chatKey)
        try selection.selectModel("claude-sonnet", local: local, chat: chatKey)
        let claudeWorkspaceConfig = try workspace.currentChatConfiguration()
        XCTAssertEqual(claudeWorkspaceConfig.provider.kind, .claude)
        XCTAssertNil(claudeWorkspaceConfig.contextCapacity, "Claude configuration must receive nil contextCapacity")

        // 7. Rebinding while Claude/Codex is selected cannot leak local capacity
        workspace.bindChatModels(selection, local: local, codex: codex, claude: claude)
        let rebindClaudeConfig = try workspace.currentChatConfiguration()
        XCTAssertEqual(rebindClaudeConfig.provider.kind, .claude)
        XCTAssertNil(rebindClaudeConfig.contextCapacity, "Rebinding while Claude selected must not leak local capacity")

        // 8. Switch back to local LiteLLM: verify capacity is still preserved
        try selection.selectProvider(.litellm, for: chatKey)
        let restoredLocalConfig = try workspace.currentChatConfiguration()
        XCTAssertEqual(restoredLocalConfig.provider.kind, .litellm)
        XCTAssertEqual(restoredLocalConfig.contextCapacity?.limit, 65_536)
        XCTAssertEqual(restoredLocalConfig.contextCapacity?.provenance, .manual)

        // 9. Switch back to Codex: verify capacity is again nil
        try selection.selectProvider(.codex, for: chatKey)
        let finalCodexConfig = try workspace.currentChatConfiguration()
        XCTAssertEqual(finalCodexConfig.provider.kind, .codex)
        XCTAssertNil(finalCodexConfig.contextCapacity, "Switching back to Codex must have nil contextCapacity")
    }

    // MARK: - 9. Settings Draft Transitions & Exact Model-ID Editing

    @MainActor
    func testSettingsDraftExactModelIDEditingAndIdentityTransitions() throws {
        let initialConnection = NativeModelConnection(
            kind: .litellm,
            baseURL: "http://127.0.0.1:8000/v1",
            modelID: "SP-qwen3.8:27b",
            customContextLimit: 32_768,
            advertisedContextLimit: 65_536
        )
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .litellm, connections: [initialConnection])

        // A direct raw advertised integer has no current catalog witness.
        XCTAssertEqual(draft.modelID, "SP-qwen3.8:27b")
        XCTAssertEqual(draft.customContextLimit, 32_768)
        XCTAssertNil(draft.advertisedContextLimit)
        XCTAssertEqual(draft.contextLimitText, "32768")
        XCTAssertEqual(draft.contextLimitPrompt, "Automatic (16,384 tokens fallback)")

        // 1. Reassigning the same exact ID preserves its values
        draft.updateModelID("SP-qwen3.8:27b")
        XCTAssertEqual(draft.modelID, "SP-qwen3.8:27b")
        XCTAssertEqual(draft.customContextLimit, 32_768)
        XCTAssertNil(draft.advertisedContextLimit)
        XCTAssertEqual(draft.contextLimitText, "32768")

        // 2. Typing model B after loading Qwen clears all Qwen capacity
        draft.updateModelID("model-b")
        XCTAssertEqual(draft.modelID, "model-b")
        XCTAssertNil(draft.customContextLimit, "Typing model B must clear customContextLimit")
        XCTAssertNil(draft.advertisedContextLimit, "Typing model B must clear advertisedContextLimit")
        XCTAssertEqual(draft.contextLimitText, "", "Typing model B must clear contextLimitText")
        XCTAssertEqual(draft.contextLimitPrompt, "Automatic (16,384 tokens fallback)")

        // 3. User enters manual limit for model B
        draft.contextLimitText = "128000"
        XCTAssertEqual(try draft.parseCustomContextLimit(), 128_000)

        // 4. Reassigning same ID "model-b" preserves model B's entered text
        draft.updateModelID("model-b")
        XCTAssertEqual(draft.contextLimitText, "128000")

        // 5. Picker selection obeys the same identity rule:
        // Selecting different model "model-c" clears custom limit and adopts its advertised limit
        draft.selectDiscoveredModel(NativeDiscoveredModel(id: "model-c", contextLimit: 96_000))
        XCTAssertEqual(draft.modelID, "model-c")
        XCTAssertEqual(draft.advertisedContextLimit, 96_000)
        XCTAssertNil(draft.customContextLimit)
        XCTAssertEqual(draft.contextLimitText, "")
        XCTAssertEqual(draft.contextLimitPrompt, "Automatic (96,000 tokens advertised)")

        // Selecting same model "model-c" from picker preserves custom limit entered for model-c
        draft.contextLimitText = "64000"
        draft.selectDiscoveredModel(NativeDiscoveredModel(id: "model-c", contextLimit: 96_000))
        XCTAssertEqual(draft.contextLimitText, "64000", "Selecting same discovered model must not erase entered limit text")

        // 6. Endpoint changes clear advertised capacity
        draft.changeEndpoint("http://127.0.0.1:9999/v1")
        XCTAssertNil(draft.advertisedContextLimit, "Endpoint change must clear advertisedContextLimit")
        XCTAssertEqual(draft.contextLimitPrompt, "Automatic (16,384 tokens fallback)")

        // 7. Provider changes cannot carry stale advertised capacity
        draft.advertisedContextLimit = 50_000
        draft.changeKind(.ollama, connections: [initialConnection])
        XCTAssertEqual(draft.kind, .ollama)
        XCTAssertNil(draft.advertisedContextLimit, "Provider change must not carry stale advertisedContextLimit")
    }
}
