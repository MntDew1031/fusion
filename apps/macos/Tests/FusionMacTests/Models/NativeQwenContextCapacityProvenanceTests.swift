import Foundation
import XCTest
@testable import FusionMac

@MainActor private final class QwenContextPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private actor QwenContextCredentialVault: NativeModelCredentialVault {
    private var value: String?
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { value }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        self.value = value
    }
}

private struct QwenContextCatalog: NativeModelCatalog {
    let entries: [NativeDiscoveredModel]
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        entries.map(\.id)
    }
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel] {
        entries
    }
}

final class NativeQwenContextCapacityProvenanceTests: XCTestCase {
    private let qwenID = "example-legacy-qwen3.8:27b"
    private let endpoint = "http://127.0.0.1:31031/v1"

    @MainActor
    func testLlamaActiveContextReachesOrdinaryChatFromExactCatalogRow() async throws {
        let model = "Qwen3.8-27B-UD-Q4_K_XL"
        let rows = try NativeModelCatalogClient.parseEntries(Data(#"""
        {"data":[{"id":"Qwen3.8-27B-UD-Q4_K_XL","meta":{"n_ctx":131072}},
                 {"id":"other","meta":{"n_ctx_train":131072}}]}
        """#.utf8), kind: .llamacpp)
        let store = NativeModelConnectionStore(preferences: QwenContextPreferences(),
            vault: QwenContextCredentialVault(), catalog: QwenContextCatalog(entries: rows))
        await store.load()
        _ = try await store.discoveredModels(kind: .llamacpp, baseURL: endpoint, apiKeyUpdate: .unchanged)
        try await store.save(kind: .llamacpp, baseURL: endpoint, modelID: model,
            advertisedContextLimit: 131_072, apiKeyUpdate: .unchanged)

        let choice = NativeChatModelChoice(provider: .llamacpp, endpoint: endpoint, modelID: model)
        let configuration = try store.chatConfiguration(choice: choice)
        XCTAssertEqual(configuration.contextCapacity?.provenance, .advertised)
        XCTAssertEqual(configuration.contextCapacity?.limit, 131_072)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity,
            purpose: .conversation).maximumOutputTokens, 32_768)

        let other = try store.chatConfiguration(choice: .init(provider: .llamacpp, endpoint: endpoint, modelID: "other"))
        XCTAssertEqual(other.contextCapacity?.provenance, .fallback)
        let worker = try NativeQwenContextNegotiation.workerBudget(for: store.connections[0], liveProof: nil)
        XCTAssertEqual(worker.evidence, .conservativeFallback)
    }

    func testCapacityVerificationControlStateRequiresConfiguredQwenTarget() {
        let needsConfiguration = NativeQwenCapacityVerificationControlState(
            kind: .litellm,
            modelID: qwenID,
            customContextLimit: nil,
            advertisedContextLimit: nil
        )
        XCTAssertEqual(needsConfiguration, .needsConfiguration)
        XCTAssertTrue(needsConfiguration.displaysControl)
        XCTAssertFalse(needsConfiguration.enablesVerification)
        XCTAssertNotNil(needsConfiguration.prerequisiteText)

        let manualTarget = NativeQwenCapacityVerificationControlState(
            kind: .litellm,
            modelID: qwenID,
            customContextLimit: 32_768,
            advertisedContextLimit: nil
        )
        XCTAssertEqual(manualTarget, .ready)
        XCTAssertTrue(manualTarget.displaysControl)
        XCTAssertTrue(manualTarget.enablesVerification)
        XCTAssertNil(manualTarget.prerequisiteText)

        let qwen4Target = NativeQwenCapacityVerificationControlState(
            kind: .litellm,
            modelID: "example-legacy-qwen4:35b",
            customContextLimit: 32_768,
            advertisedContextLimit: nil
        )
        XCTAssertEqual(qwen4Target, .ready)

        let unsupportedManualTarget = NativeQwenCapacityVerificationControlState(
            kind: .litellm,
            modelID: qwenID,
            customContextLimit: 16_383,
            advertisedContextLimit: nil
        )
        XCTAssertEqual(unsupportedManualTarget, .needsConfiguration)
        XCTAssertFalse(unsupportedManualTarget.enablesVerification)

        let minimumManualTarget = NativeQwenCapacityVerificationControlState(
            kind: .litellm,
            modelID: qwenID,
            customContextLimit: 16_384,
            advertisedContextLimit: nil
        )
        XCTAssertEqual(minimumManualTarget, .ready)
        XCTAssertTrue(minimumManualTarget.enablesVerification)

        let hidden = NativeQwenCapacityVerificationControlState(
            kind: .litellm,
            modelID: "other-model",
            customContextLimit: nil,
            advertisedContextLimit: 32_768
        )
        XCTAssertEqual(hidden, .hidden)
        XCTAssertFalse(hidden.displaysControl)

        let wrongProvider = NativeQwenCapacityVerificationControlState(
            kind: .ollama,
            modelID: qwenID,
            customContextLimit: nil,
            advertisedContextLimit: 32_768
        )
        XCTAssertEqual(wrongProvider, .hidden)

        let ready = NativeQwenCapacityVerificationControlState(
            kind: .litellm,
            modelID: qwenID,
            customContextLimit: nil,
            advertisedContextLimit: 32_768
        )
        XCTAssertEqual(ready, .ready)
        XCTAssertTrue(ready.displaysControl)
        XCTAssertTrue(ready.enablesVerification)
        XCTAssertNil(ready.prerequisiteText)
    }

    @MainActor
    func testSuccessfulLocalLiteLLMModelsExactQwenDiscoveryRaisesBudgetWithReserveAccounting() async throws {
        // Trust boundary under test: a bounded successful local LiteLLM GET
        // /v1/models row for the exact alias, carrying max_input_tokens (including
        // LiteLLM's model_info.max_input_tokens representation), may raise capacity.
        let discovered = try XCTUnwrap(NativeModelCatalogClient.parseEntries(Data(#"""
        {
            "data":[{
                "id":"example-legacy-qwen3.8:27b",
                "model_info":{"max_input_tokens":32768}
            }]
        }
        """#.utf8), kind: .litellm).first)
        let preferences = QwenContextPreferences()
        let store = NativeModelConnectionStore(
            preferences: preferences,
            vault: QwenContextCredentialVault(),
            catalog: QwenContextCatalog(entries: [discovered])
        )
        await store.load()

        // A raw value with no successful discovery cannot mint advertised authority.
        try await store.save(
            kind: .litellm,
            baseURL: endpoint,
            modelID: discovered.id,
            advertisedContextLimit: discovered.contextLimit,
            apiKeyUpdate: .unchanged
        )
        XCTAssertEqual(try store.configuration().contextCapacity?.source, .fallback)

        // The catalog abstraction is the bounded successful GET boundary. Saving the
        // exact returned row/value now retains a process-local route-bound witness.
        _ = try await store.discoveredModels(
            kind: .litellm,
            baseURL: endpoint,
            apiKeyUpdate: .unchanged
        )
        try await store.save(
            kind: .litellm,
            baseURL: endpoint,
            modelID: discovered.id,
            advertisedContextLimit: discovered.contextLimit,
            apiKeyUpdate: .unchanged
        )
        let connection = try XCTUnwrap(store.connections.first { $0.kind == .litellm })

        XCTAssertEqual(connection.contextCapacity.limit, 32_768)
        XCTAssertEqual(connection.contextCapacity.source, .serverAdvertised)
        XCTAssertEqual(connection.contextCapacity.advertisedMetadataAvailability, .available)

        let policy = try NativeChatContextBudgetPolicy.resolve(
            connection.contextCapacity,
            purpose: .conversation
        )
        XCTAssertEqual(policy.capacity.source, .serverAdvertised)
        XCTAssertEqual(policy.outputReserve, 8_192)
        XCTAssertEqual(policy.framingReserve, 2_048)
        XCTAssertEqual(policy.modelInputAllowance, 22_528)
        XCTAssertEqual(policy.budget.maximumEstimatedInputTokens, 16_384)
        XCTAssertEqual(
            policy.outputReserve + policy.framingReserve + policy.modelInputAllowance,
            policy.capacity.limit
        )

        // `/v1/models` is an advertisement boundary, not proof that the worker
        // route accepts the advertised combined input/output window.
        let advertisedOnly = try NativeQwenContextNegotiation.workerBudget(
            for: connection,
            liveProof: nil
        )
        XCTAssertEqual(advertisedOnly.evidence, .serverAdvertised)
        XCTAssertEqual(advertisedOnly.advertisedContextLimit, 32_768)
        XCTAssertNil(advertisedOnly.confirmedContextLimit)
        XCTAssertEqual(advertisedOnly.effectiveContextLimit, 16_384)
        XCTAssertEqual(advertisedOnly.effectiveInputTokens, 6_144)
        XCTAssertEqual(advertisedOnly.maximumOutputTokens, 8_192)
        XCTAssertEqual(advertisedOnly.framingReserveTokens, 2_048)

        // Fixture for the later live-probe boundary: exact route, exact model,
        // server-observed input, full output reserve, and preserved end markers.
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let confirmed = try NativeQwenContextNegotiation.workerBudget(
            for: connection,
            liveProof: proof
        )
        XCTAssertEqual(confirmed.evidence, .liveConfirmed)
        XCTAssertEqual(confirmed.advertisedContextLimit, 32_768)
        XCTAssertEqual(confirmed.confirmedContextLimit, 32_768)
        XCTAssertEqual(confirmed.resolution.capacity.source, .liveProven)
        XCTAssertEqual(confirmed.effectiveContextLimit, 32_768)
        XCTAssertEqual(confirmed.effectiveInputTokens, 16_384)
        XCTAssertEqual(confirmed.maximumOutputTokens, 8_192)
        XCTAssertEqual(confirmed.framingReserveTokens, 2_048)
        XCTAssertEqual(
            confirmed.resolution.outputReserve + confirmed.resolution.framingReserve
                + confirmed.resolution.modelInputAllowance,
            confirmed.effectiveContextLimit
        )

        // The witness is intentionally not persisted. Reopening requires a fresh
        // successful discovery before automatic capacity can rise again.
        let reopened = NativeModelConnectionStore(
            preferences: preferences,
            vault: QwenContextCredentialVault(),
            catalog: QwenContextCatalog(entries: [discovered])
        )
        await reopened.load()
        let reopenedConnection = try XCTUnwrap(
            reopened.connections.first { $0.kind == .litellm }
        )
        XCTAssertEqual(try reopened.configuration().contextCapacity?.source, .fallback)
        XCTAssertNil(reopenedConnection.advertisedContextLimit)
        let reopenedBudget = try NativeQwenContextNegotiation.workerBudget(
            for: reopenedConnection,
            liveProof: proof
        )
        XCTAssertEqual(reopenedBudget.evidence, .conservativeFallback)
        XCTAssertEqual(reopenedBudget.effectiveInputTokens, 6_144)
    }

    func testAdvertisedCapacityFallsBackForMalformedUnverifiedNonQwenRemoteAndSubscriptionValues() throws {
        let malformedDiscovery = try XCTUnwrap(NativeModelCatalogClient.parseEntries(Data(#"""
        {
            "data":[{
                "id":"example-legacy-qwen3.8:27b",
                "model_info":{"max_input_tokens":"32768"}
            }]
        }
        """#.utf8), kind: .litellm).first)
        XCTAssertEqual(malformedDiscovery.contextAdvertisement, .ambiguous)
        XCTAssertNil(malformedDiscovery.contextLimit)

        let malformedAdvertisements: [NativeModelContextAdvertisement] = [
            .absent,
            .ambiguous,
            .advertised(0),
            .advertised(NativeModelContextCapacity.maximumLimit + 1)
        ]
        for advertisement in malformedAdvertisements {
            let capacity = NativeModelContextCapacity.resolve(
                manual: nil,
                advertisement: advertisement
            )
            XCTAssertEqual(capacity.limit, NativeModelContextCapacity.fallbackLimit)
            XCTAssertEqual(capacity.source, .fallback)
        }

        let rejectedConnections = [
            NativeModelConnection(
                kind: .litellm,
                baseURL: endpoint,
                modelID: "nearby-qwen-alias",
                advertisedContextLimit: 32_768
            ),
            NativeModelConnection(
                kind: .litellm,
                baseURL: endpoint,
                modelID: qwenID,
                advertisedContextLimit: 0
            ),
            NativeModelConnection(
                kind: .litellm,
                baseURL: endpoint,
                modelID: qwenID,
                advertisedContextLimit: NativeModelContextCapacity.maximumLimit + 1
            ),
            NativeModelConnection(
                kind: .custom,
                baseURL: "http://127.0.0.1:31031/v1",
                modelID: qwenID,
                advertisedContextLimit: 32_768
            ),
            NativeModelConnection(
                kind: .litellm,
                baseURL: "https://public.example/v1",
                modelID: qwenID,
                advertisedContextLimit: 32_768
            ),
            NativeModelConnection(
                kind: .codex,
                baseURL: "",
                modelID: qwenID,
                advertisedContextLimit: 32_768
            )
        ]
        for connection in rejectedConnections {
            XCTAssertEqual(connection.contextCapacity.limit, NativeModelContextCapacity.fallbackLimit)
            XCTAssertEqual(connection.contextCapacity.source, .fallback)
            XCTAssertEqual(connection.contextCapacity.advertisedMetadataAvailability, .ambiguous)
            XCTAssertNil(connection.advertisedContextLimit)
            let workerBudget = try NativeQwenContextNegotiation.workerBudget(
                for: connection,
                liveProof: nil
            )
            XCTAssertEqual(workerBudget.evidence, .conservativeFallback)
            XCTAssertNil(workerBudget.advertisedContextLimit)
            XCTAssertNil(workerBudget.confirmedContextLimit)
            XCTAssertEqual(workerBudget.effectiveInputTokens, 6_144)
        }
    }

    @MainActor
    func testWorkerBudgetRequiresCompatibleAdvertisementAndLiveCapabilityEvidence() async throws {
        // Trust boundary under test: only the process-local witness from the exact
        // LiteLLM `/v1/models` row can pair with exact live capability evidence.
        let discovered = NativeDiscoveredModel(
            id: qwenID,
            contextAdvertisement: .advertised(32_768)
        )
        let store = NativeModelConnectionStore(
            preferences: QwenContextPreferences(),
            vault: QwenContextCredentialVault(),
            catalog: QwenContextCatalog(entries: [discovered])
        )
        await store.load()
        _ = try await store.discoveredModels(
            kind: .litellm,
            baseURL: endpoint,
            apiKeyUpdate: .unchanged
        )
        try await store.save(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            advertisedContextLimit: 32_768,
            apiKeyUpdate: .unchanged
        )
        let connection = try XCTUnwrap(store.connections.first { $0.kind == .litellm })

        let incompatibleLimit = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 20_000,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let incompatibleBudget = try NativeQwenContextNegotiation.workerBudget(
            for: connection,
            liveProof: incompatibleLimit
        )
        XCTAssertEqual(incompatibleBudget.evidence, .serverAdvertised)
        XCTAssertEqual(incompatibleBudget.advertisedContextLimit, 32_768)
        XCTAssertNil(incompatibleBudget.confirmedContextLimit)
        XCTAssertEqual(incompatibleBudget.effectiveInputTokens, 6_144)

        let insufficientOutputProof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 28_672,
            requestedOutputTokens: 4_096,
            preservedBoundaryMarkers: true
        )
        XCTAssertEqual(
            try NativeQwenContextNegotiation.workerBudget(
                for: connection,
                liveProof: insufficientOutputProof
            ).effectiveInputTokens,
            6_144
        )

        let excessiveOutputProof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 16_384,
            requestedOutputTokens: 16_384,
            preservedBoundaryMarkers: true
        )
        let undersizedInputBudget = try NativeQwenContextNegotiation.workerBudget(
            for: connection,
            liveProof: excessiveOutputProof
        )
        XCTAssertEqual(undersizedInputBudget.evidence, .serverAdvertised)
        XCTAssertNil(undersizedInputBudget.confirmedContextLimit)
        XCTAssertEqual(undersizedInputBudget.effectiveInputTokens, 6_144)

        let proofWithoutAdvertisement = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        try await store.save(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            customContextLimit: 20_000,
            advertisedContextLimit: 32_768,
            apiKeyUpdate: .unchanged
        )
        let manualAndAdvertised = try XCTUnwrap(
            store.connections.first { $0.kind == .litellm }
        )
        XCTAssertEqual(manualAndAdvertised.contextCapacity.source, .manualConfigured)
        XCTAssertEqual(manualAndAdvertised.advertisedContextLimit, 32_768)
        let explicitManualBudget = try NativeQwenContextNegotiation.workerBudget(
            for: manualAndAdvertised,
            liveProof: proofWithoutAdvertisement
        )
        XCTAssertEqual(explicitManualBudget.evidence, .liveConfirmed)
        XCTAssertNil(explicitManualBudget.advertisedContextLimit)
        XCTAssertEqual(explicitManualBudget.confirmedContextLimit, 20_000)
        XCTAssertEqual(explicitManualBudget.effectiveInputTokens, 9_760)

        let manualOnly = NativeModelConnection(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            customContextLimit: 32_768
        )
        let manualOnlyWithoutProof = try NativeQwenContextNegotiation.workerBudget(
            for: manualOnly,
            liveProof: nil
        )
        XCTAssertEqual(manualOnlyWithoutProof.evidence, .conservativeFallback)
        XCTAssertNil(manualOnlyWithoutProof.advertisedContextLimit)
        XCTAssertNil(manualOnlyWithoutProof.confirmedContextLimit)
        XCTAssertEqual(manualOnlyWithoutProof.effectiveInputTokens, 6_144)

        let manualOnlyWithProof = try NativeQwenContextNegotiation.workerBudget(
            for: manualOnly,
            liveProof: proofWithoutAdvertisement
        )
        XCTAssertEqual(manualOnlyWithProof.evidence, .liveConfirmed)
        XCTAssertNil(manualOnlyWithProof.advertisedContextLimit)
        XCTAssertEqual(manualOnlyWithProof.confirmedContextLimit, 32_768)
        XCTAssertEqual(manualOnlyWithProof.effectiveInputTokens, 16_384)
    }

    @MainActor
    func testQwenAdvertisementIsBoundToCredentialUsedForSuccessfulDiscovery() async throws {
        let discovered = NativeDiscoveredModel(
            id: qwenID,
            contextAdvertisement: .advertised(32_768)
        )
        let store = NativeModelConnectionStore(
            preferences: QwenContextPreferences(),
            vault: QwenContextCredentialVault(),
            catalog: QwenContextCatalog(entries: [discovered])
        )
        await store.load()

        _ = try await store.discoveredModels(
            kind: .litellm,
            baseURL: endpoint,
            apiKeyUpdate: .replace("synthetic-key-a")
        )
        try await store.save(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            advertisedContextLimit: 32_768,
            apiKeyUpdate: .replace("synthetic-key-b")
        )
        XCTAssertEqual(try store.configuration().contextCapacity?.source, .fallback)

        _ = try await store.discoveredModels(
            kind: .litellm,
            baseURL: endpoint,
            apiKeyUpdate: .unchanged
        )
        try await store.save(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            advertisedContextLimit: 32_768,
            apiKeyUpdate: .unchanged
        )
        XCTAssertEqual(try store.configuration().contextCapacity?.source, .serverAdvertised)
    }

    func testNegotiatedCapacityPolicyRejectsExtremeExplicitLimitWithoutOverflow() {
        let invalid = NativeModelContextCapacity(limit: Int.max, provenance: .advertised)
        XCTAssertThrowsError(try NativeChatContextBudgetPolicy.resolve(invalid, purpose: .conversation)) {
            XCTAssertEqual($0 as? NativeChatContextPlanningError, .invalidBudget)
        }
    }

    func testQwenDiscoveryDistinguishesAdvertisedAbsentAndAmbiguousMetadata() throws {
        let advertised = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
            "data":[{"id":"example-legacy-qwen3.8:27b","max_input_tokens":32768}]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(advertised.first?.contextAdvertisement, .advertised(32_768))
        XCTAssertEqual(advertised.first?.contextLimit, 32_768)

        let absent = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
            "data":[{"id":"example-legacy-qwen3.8:27b"}]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(absent.first?.contextAdvertisement, .absent)
        XCTAssertNil(absent.first?.contextLimit)

        let ambiguous = try NativeModelCatalogClient.parseEntries(Data(#"""
        {
            "data":[
                {"id":"example-legacy-qwen3.8:27b","max_input_tokens":32768},
                {"id":"example-legacy-qwen3.8:27b","context_length":"32768"}
            ]
        }
        """#.utf8), kind: .litellm)
        XCTAssertEqual(ambiguous.first?.contextAdvertisement, .ambiguous)
        XCTAssertNil(ambiguous.first?.contextLimit)
    }

    func testQwenManualCapacityRemainsConfiguredUntilExactLiveProofIsApplied() throws {
        let connection = NativeModelConnection(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            customContextLimit: 32_768,
            advertisedContextLimit: nil
        )
        XCTAssertEqual(connection.contextCapacity.source, .manualConfigured)
        XCTAssertFalse(connection.contextCapacity.isMeasuredServerLimit)

        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let verified = connection.resolvedContextCapacity(liveProof: proof)
        XCTAssertEqual(verified.limit, 32_768)
        XCTAssertEqual(verified.provenance, .manual)
        XCTAssertEqual(verified.source, .liveProven)
        XCTAssertEqual(verified.provenContextLimit, 32_768)
        XCTAssertTrue(verified.isMeasuredServerLimit)
    }

    func testCapacityResolutionRetainsAdvertisementSourceWithoutTrustingAmbiguity() {
        let advertised = NativeModelContextCapacity.resolve(
            manual: nil,
            advertisement: .advertised(32_768)
        )
        XCTAssertEqual(advertised.limit, 32_768)
        XCTAssertEqual(advertised.source, .serverAdvertised)
        XCTAssertEqual(advertised.advertisedMetadataAvailability, .available)

        let manualWithAmbiguity = NativeModelContextCapacity.resolve(
            manual: 32_768,
            advertisement: .ambiguous
        )
        XCTAssertEqual(manualWithAmbiguity.limit, 32_768)
        XCTAssertEqual(manualWithAmbiguity.source, .manualConfigured)
        XCTAssertEqual(manualWithAmbiguity.advertisedMetadataAvailability, .ambiguous)

        let fallbackWithAmbiguity = NativeModelContextCapacity.resolve(
            manual: nil,
            advertisement: .ambiguous
        )
        XCTAssertEqual(fallbackWithAmbiguity.limit, NativeModelContextCapacity.fallbackLimit)
        XCTAssertEqual(fallbackWithAmbiguity.source, .fallback)
        XCTAssertEqual(fallbackWithAmbiguity.advertisedMetadataAvailability, .ambiguous)
    }

    func testProofCannotRaiseCapacityOrCrossExactModelIdentity() throws {
        let connection = NativeModelConnection(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            customContextLimit: 32_768
        )
        let insufficient = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 20_000,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        XCTAssertEqual(connection.resolvedContextCapacity(liveProof: insufficient).source, .manualConfigured)

        let nearbyAlias = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: "example-legacy-qwen3.8:27b",
            serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        XCTAssertEqual(connection.resolvedContextCapacity(liveProof: nearbyAlias).source, .manualConfigured)

        let noConfiguredIncrease = NativeModelConnection(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID
        ).resolvedContextCapacity(liveProof: try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        ))
        XCTAssertEqual(noConfiguredIncrease.limit, NativeModelContextCapacity.fallbackLimit)
        XCTAssertEqual(noConfiguredIncrease.source, .liveProven)
        XCTAssertEqual(noConfiguredIncrease.provenContextLimit, 32_768)
    }

    func testMalformedLiveEvidenceFailsClosed() {
        XCTAssertThrowsError(try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: false
        )) { error in
            XCTAssertEqual(error as? NativeModelContextLiveProofError, .insufficientEvidence)
        }

        XCTAssertThrowsError(try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: "https://public.example/v1",
            modelID: qwenID,
            serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )) { error in
            XCTAssertEqual(error as? NativeModelContextLiveProofError, .invalidScope)
        }
    }

    func testLiveProofIsEphemeralAcrossCapacityEncoding() throws {
        let connection = NativeModelConnection(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            customContextLimit: 32_768
        )
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 24_576,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let verified = connection.resolvedContextCapacity(liveProof: proof)
        let decoded = try JSONDecoder().decode(
            NativeModelContextCapacity.self,
            from: JSONEncoder().encode(verified)
        )

        XCTAssertEqual(decoded.limit, 32_768)
        XCTAssertEqual(decoded.provenance, .manual)
        XCTAssertEqual(decoded.source, .manualConfigured)
        XCTAssertFalse(decoded.isMeasuredServerLimit)
    }

    func testBudgetPolicyExpandsOnlyLiveProvenInputCapacity() throws {
        let connection = NativeModelConnection(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            customContextLimit: 40_960
        )
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: qwenID,
            serverObservedInputTokens: 30_720,
            requestedOutputTokens: 10_240,
            preservedBoundaryMarkers: true
        )
        let capacity = connection.resolvedContextCapacity(liveProof: proof)
        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)

        XCTAssertEqual(resolution.capacity.source, .liveProven)
        XCTAssertEqual(resolution.capacity.limit, 40_960)
        XCTAssertEqual(resolution.maximumOutputTokens, 10_240)
        XCTAssertEqual(resolution.budget.maximumEstimatedInputTokens, 17_202)
        XCTAssertEqual(resolution.budget.maximumUTF8Bytes, 68_808)
        XCTAssertGreaterThan(resolution.budget.maximumEstimatedInputTokens, NativeChatContextBudget.nativeDefault.maximumEstimatedInputTokens)
        XCTAssertGreaterThan(resolution.budget.maximumUTF8Bytes, NativeChatContextBudget.nativeDefault.maximumUTF8Bytes)

        let previousReserve = try NativeModelContextLiveProof(kind: .litellm, baseURL: endpoint,
            modelID: qwenID, serverObservedInputTokens: 32_768, requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true)
        let deployed = try NativeChatContextBudgetPolicy.resolve(
            connection.resolvedContextCapacity(liveProof: previousReserve), purpose: .conversation)
        XCTAssertEqual(deployed.maximumOutputTokens, 10_240)
        XCTAssertEqual(deployed.budget.maximumEstimatedInputTokens, 17_202)
        XCTAssertEqual(deployed.budget.maximumUTF8Bytes, 68_808)
    }
}
