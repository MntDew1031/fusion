import XCTest
@testable import FusionMac

final class NativeChatContextBudgetPolicyTests: XCTestCase {

    func test74NHistoricalProofAuthorizesRepartitionedVerifiedWindow() throws {
        let endpoint = "http://127.0.0.1:8080"
        for modelID in ["example-legacy-qwen3.8:27b", "example-legacy-qwen4:35b"] {
            let proof = try NativeModelContextLiveProof(kind: .litellm, baseURL: endpoint,
                modelID: modelID, serverObservedInputTokens: 122_349,
                requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
            let capacity = NativeModelContextCapacity(limit: 130_541, provenance: .manual)
                .applying(liveProof: proof, kind: .litellm, baseURL: endpoint, modelID: modelID)
            let provider = NativeLocalModelProvider(kind: .litellm, providerId: "litellm",
                modelId: modelID, baseUrl: endpoint)
            let ordinary = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
            XCTAssertEqual(ordinary.capacity.limit, 130_541)
            XCTAssertEqual(ordinary.maximumOutputTokens, 32_635)
            XCTAssertGreaterThan(ordinary.budget.maximumEstimatedInputTokens, 16_384)
            XCTAssertNotNil(try NativeRuntimeExpandedFrameAuthorization.liveProven(resolution: ordinary, provider: provider))
            let hardLimited = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
                providerMaximumOutputTokens: 4_096)
            XCTAssertEqual(hardLimited.maximumOutputTokens, 4_096)
            XCTAssertGreaterThan(hardLimited.budget.maximumEstimatedInputTokens, 16_384)
            XCTAssertNotNil(try NativeRuntimeExpandedFrameAuthorization.liveProven(resolution: hardLimited, provider: provider))
            for resolution in [ordinary, hardLimited] {
                XCTAssertEqual(resolution.outputReserve + resolution.framingReserve + resolution.modelInputAllowance, capacity.limit)
                XCTAssertLessThanOrEqual(resolution.budget.maximumEstimatedInputTokens, resolution.modelInputAllowance)
            }
        }
    }

    func testOutputMetadataBelowVerifiedReservePreservesVerifiedInputCapacity() throws {
        let capacity = NativeModelContextCapacity(limit: 131_072, provenance: .manual)
        let limited = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation, providerMaximumOutputTokens: 4_096)
        XCTAssertEqual(limited.maximumOutputTokens, 4_096)
        XCTAssertEqual(limited.budget.maximumEstimatedInputTokens, 16_384)
        let proof = try NativeModelContextLiveProof(kind: .ollama, baseURL: "http://127.0.0.1:11434",
            modelID: "fixture", serverObservedInputTokens: 122_880, requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
        let proven = capacity.applying(liveProof: proof, kind: .ollama, baseURL: "http://127.0.0.1:11434", modelID: "fixture")
        let provider = NativeLocalModelProvider(kind: .ollama, providerId: "ollama",
            modelId: "fixture", baseUrl: "http://127.0.0.1:11434")
        let exact = try NativeChatContextBudgetPolicy.resolve(proven, purpose: .conversation)
        XCTAssertEqual(exact.maximumOutputTokens, 32_768)
        XCTAssertGreaterThan(exact.budget.maximumUTF8Bytes, 65_536)
        XCTAssertNotNil(try NativeRuntimeExpandedFrameAuthorization.liveProven(resolution: exact, provider: provider))

        let resolution = try NativeChatContextBudgetPolicy.resolve(proven, purpose: .conversation,
            providerMaximumOutputTokens: 4_096)
        XCTAssertEqual(resolution.maximumOutputTokens, 4_096)
        XCTAssertGreaterThan(resolution.budget.maximumUTF8Bytes, 65_536)
        XCTAssertNotNil(try NativeRuntimeExpandedFrameAuthorization.liveProven(resolution: resolution, provider: provider))
    }

    func test74NOutputTargetsHonorProviderAllowanceSettingsAndTotalWindow() throws {
        let capacity = NativeModelContextCapacity(limit: 65_536, provenance: .manual)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
            providerMaximumOutputTokens: 24_000).maximumOutputTokens, 24_000)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
            providerMaximumOutputTokens: 48_000).maximumOutputTokens, 32_768)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
            providerMaximumOutputTokens: 24_000, localGenerationOutputAllowanceTokens: 12_000).maximumOutputTokens, 12_000)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
            requestedOutputOverrideTokens: 28_000).maximumOutputTokens, 28_000)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
            providerMaximumOutputTokens: 4_096, requestedOutputOverrideTokens: 28_000).maximumOutputTokens, 4_096)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
            providerMaximumOutputTokens: 24_000, requestedOutputOverrideTokens: 4_096).maximumOutputTokens, 24_000)
        for limit in [16_384, 32_768, 65_536, 130_541] {
            let resolution = try NativeChatContextBudgetPolicy.resolve(.init(limit: limit, provenance: .manual),
                purpose: .conversation, providerMaximumOutputTokens: 131_072)
            let margin = max(128, (limit + 19) / 20)
            XCTAssertLessThanOrEqual(resolution.outputReserve + max(1_024, resolution.framingReserve) + margin + 256, limit)
            XCTAssertLessThanOrEqual(resolution.budget.maximumEstimatedInputTokens, 16_384)
        }
        for invalid in [0, 63, 65_537, Int.max] {
            XCTAssertThrowsError(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
                localGenerationOutputAllowanceTokens: invalid))
        }
        for invalid in [0, 63, 32_769, Int.max] {
            XCTAssertThrowsError(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation,
                requestedOutputOverrideTokens: invalid))
        }
    }

    func test74NRepartitionedProofStillRejectsWrongRouteAndInvalidOutput() throws {
        let endpoint = "http://127.0.0.1:8080"
        let proof = try NativeModelContextLiveProof(kind: .litellm, baseURL: endpoint,
            modelID: "example-legacy-qwen4:35b", serverObservedInputTokens: 122_349,
            requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
        let capacity = NativeModelContextCapacity(limit: 130_541, provenance: .manual)
            .applying(liveProof: proof, kind: .litellm, baseURL: endpoint, modelID: "example-legacy-qwen4:35b")
        XCTAssertTrue(capacity.hasLiveProof(kind: .litellm, baseURL: endpoint,
            modelID: "example-legacy-qwen4:35b", requestedOutputTokens: 32_768))
        for output in [0, 63, 32_769, 130_541, Int.max] {
            XCTAssertFalse(capacity.hasLiveProof(kind: .litellm, baseURL: endpoint,
                modelID: "example-legacy-qwen4:35b", requestedOutputTokens: output))
        }
        XCTAssertFalse(capacity.hasLiveProof(kind: .litellm, baseURL: endpoint,
            modelID: "example-legacy-qwen3.8:27b", requestedOutputTokens: 32_768))
        XCTAssertFalse(capacity.hasLiveProof(kind: .custom, baseURL: endpoint,
            modelID: "example-legacy-qwen4:35b", requestedOutputTokens: 32_768))
        XCTAssertFalse(capacity.hasLiveProof(kind: .litellm, baseURL: "http://127.0.0.1:8081",
            modelID: "example-legacy-qwen4:35b", requestedOutputTokens: 32_768))
    }

    func testKnownConversationCapacityReservesOneQuarterUpTo32K() throws {
        for provenance in [NativeModelContextCapacityProvenance.manual, .advertised] {
            for (capacity, expected) in [(16_384, 4_096), (32_768, 8_192), (65_536, 16_384), (131_072, 32_768), (200_000, 32_768)] {
                let resolution = try NativeChatContextBudgetPolicy.resolve(.init(limit: capacity, provenance: provenance), purpose: .conversation)
                XCTAssertEqual(resolution.maximumOutputTokens, expected)
                XCTAssertLessThanOrEqual(resolution.budget.maximumEstimatedInputTokens, 16_384)
                XCTAssertLessThanOrEqual(resolution.budget.maximumUTF8Bytes, 65_536)
            }
        }
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation).maximumOutputTokens, 8_192)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(.init(limit: 131_072, provenance: .manual), purpose: .localWorker).maximumOutputTokens, 8_192)
    }

    func testConversationReservesReasoningOutputWithoutExpandingContext() throws {
        let conversation = try NativeChatContextBudgetPolicy.resolve(nil, purpose: .conversation)
        let summary = try NativeChatContextBudgetPolicy.resolve(nil)
        XCTAssertEqual(conversation.maximumOutputTokens, 8192)
        XCTAssertEqual(conversation.budget.maximumEstimatedInputTokens, 6144)
        XCTAssertEqual(conversation.budget.maximumUTF8Bytes, 24576)
        XCTAssertEqual(summary.maximumOutputTokens, 2048)
        XCTAssertEqual(summary.budget.maximumEstimatedInputTokens, 12288)
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: [],
            prompt: String(repeating: "x", count: 24577), budget: conversation.budget))
    }

    /// The native default gains history slots only: 60 messages under the
    /// same byte, UTF-16 and token ceilings. Explicit budgets cannot exceed it.
    func testNativeDefaultRaisesOnlyHistorySlots() throws {
        let native = NativeChatContextBudget.nativeDefault
        XCTAssertEqual(NativeRuntimeProtocolV1.maximumHistoryMessages, 60)
        XCTAssertEqual(native.maximumHistoryMessages, 60)
        XCTAssertEqual(native.maximumUTF8Bytes, 65_536)
        XCTAssertEqual(native.maximumUTF16Units, NativeRuntimeProtocolV1.maximumConversationCharacters)
        XCTAssertEqual(native.maximumEstimatedInputTokens, 16_384)
        XCTAssertNoThrow(try NativeChatContextBudget(maximumHistoryMessages: 60, maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536, maximumEstimatedInputTokens: 16_384))
        XCTAssertThrowsError(try NativeChatContextBudget(maximumHistoryMessages: 61, maximumUTF8Bytes: 65_536,
            maximumUTF16Units: 65_536, maximumEstimatedInputTokens: 16_384))
        for purpose in [NativeChatContextBudgetPolicy.Purpose.summary, .conversation, .localWorker] {
            let resolution = try NativeChatContextBudgetPolicy.resolve(nil, purpose: purpose)
            XCTAssertEqual(resolution.budget.maximumHistoryMessages, 60)
        }
        // 60 tiny messages fit the slot ceiling; a 61st is refused on count alone.
        let sixty = (0..<60).map { NativeChatHistoryMessage(role: $0.isMultiple(of: 2) ? .user : .assistant, content: "m") }
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: sixty, prompt: "p", budget: native))
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(
            history: sixty + [NativeChatHistoryMessage(role: .user, content: "m")], prompt: "p", budget: native))
    }

    func testConversationScalingKeepsSmallCapacityAndAllBounds() throws {
        for limit in [1000, 1200, 8192, 10240, 10241, 12288, 16383, 16384, 32768, 2000000] {
            let capacity = NativeModelContextCapacity(limit: limit, provenance: .manual)
            let conversation = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
            let summary = try NativeChatContextBudgetPolicy.resolve(capacity)
            if limit <= 8192 { XCTAssertEqual(conversation, summary) }
            XCTAssertEqual(conversation.capacity, capacity)
            XCTAssertLessThanOrEqual(conversation.maximumOutputTokens, 32768)
            XCTAssertEqual(conversation.outputReserve + conversation.framingReserve + conversation.modelInputAllowance, limit)
            XCTAssertGreaterThan(conversation.modelInputAllowance, 0)
            XCTAssertLessThanOrEqual(conversation.budget.maximumEstimatedInputTokens, conversation.modelInputAllowance)
        }
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(.init(limit: 12288, provenance: .manual), purpose: .conversation).maximumOutputTokens, 3072)
    }

    func testLiveProvenCapacityExpandsInputWhileManualCapacityRemainsConservative() throws {
        let endpoint = "http://10.168.1.146:31031/v1"
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: "example-legacy-qwen3.8:27b",
            serverObservedInputTokens: 97_695,
            requestedOutputTokens: 32_565,
            preservedBoundaryMarkers: true
        )
        let manual = NativeModelContextCapacity(limit: 130_260, provenance: .manual)
        let live = manual.applying(
            liveProof: proof,
            kind: .litellm,
            baseURL: endpoint,
            modelID: "example-legacy-qwen3.8:27b"
        )

        let conservative = try NativeChatContextBudgetPolicy.resolve(manual, purpose: .conversation)
        let expanded = try NativeChatContextBudgetPolicy.resolve(live, purpose: .conversation)
        let worker = try NativeChatContextBudgetPolicy.resolve(live, purpose: .localWorker)

        XCTAssertEqual(conservative.budget.maximumEstimatedInputTokens, 16_384)
        XCTAssertEqual(conservative.budget.maximumUTF8Bytes, 65_536)
        XCTAssertEqual(expanded.capacity.source, .liveProven)
        XCTAssertEqual(expanded.budget.maximumEstimatedInputTokens, 54_708)
        XCTAssertEqual(expanded.budget.maximumUTF8Bytes, 218_832)
        XCTAssertEqual(expanded.budget.maximumUTF16Units, 218_832)
        XCTAssertEqual(worker.budget.maximumEstimatedInputTokens, 16_384)
        XCTAssertEqual(worker.budget.maximumUTF8Bytes, 65_536)
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(
            history: [], prompt: String(repeating: "x", count: 70_000), budget: expanded.budget
        ))
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(
            history: [], prompt: String(repeating: "x", count: 218_833), budget: expanded.budget
        ))
    }

    // MARK: - Nil Fallback

    /// Tests that nil capacity resolves to the documented fallback limit of 16,384 tokens
    /// with `.fallback` provenance and exact derived reserve and budget limits.
    func testNilCapacityResolvesDocumentedFallbackWithFallbackProvenance() throws {
        let resolution = try NativeChatContextBudgetPolicy.resolve(nil)

        XCTAssertEqual(resolution.capacity.limit, NativeModelContextCapacity.fallbackLimit)
        XCTAssertEqual(resolution.capacity.limit, 16_384)
        XCTAssertEqual(resolution.capacity.provenance, .fallback)

        // For limit 16,384:
        // outputReserve = min(2048, max(256, 16384 / 4 = 4096)) = 2048
        // framingReserve = min(2048, max(128, 16384 / 8 = 2048)) = 2048
        // modelInputAllowance = 16384 - 2048 - 2048 = 12288
        XCTAssertEqual(resolution.outputReserve, 2048)
        XCTAssertEqual(resolution.maximumOutputTokens, 2048)
        XCTAssertEqual(resolution.framingReserve, 2048)
        XCTAssertEqual(resolution.modelInputAllowance, 12_288)

        // Budget fields:
        // effective = min(16384, 12288) = 12288
        // utf8 = min(65536, 12288 * 4 = 49152) = 49152
        // utf16 = min(65536, 49152) = 49152
        // history = nativeDefault.maximumHistoryMessages (60)
        XCTAssertEqual(resolution.budget.maximumEstimatedInputTokens, 12_288)
        XCTAssertEqual(resolution.budget.maximumUTF8Bytes, 49_152)
        XCTAssertEqual(resolution.budget.maximumUTF16Units, 49_152)
        XCTAssertEqual(resolution.budget.maximumHistoryMessages, NativeChatContextBudget.nativeDefault.maximumHistoryMessages)
        XCTAssertEqual(resolution.budget.maximumHistoryMessages, 60)
    }

    // MARK: - Exact Min / Max

    /// Tests exact minimum capacity limit (1,000 tokens).
    func testExactMinimumCapacity1000() throws {
        let capacity = NativeModelContextCapacity(limit: NativeModelContextCapacity.minimumLimit, provenance: .manual)
        XCTAssertEqual(capacity.limit, 1_000)

        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity)

        XCTAssertEqual(resolution.capacity, capacity)
        XCTAssertEqual(resolution.capacity.provenance, .manual)

        // limit 1,000:
        // outputReserve = min(2048, max(256, 1000 / 4 = 250)) = 256
        // framingReserve = min(2048, max(128, 1000 / 8 = 125)) = 128
        // modelInputAllowance = 1000 - 256 - 128 = 616
        XCTAssertEqual(resolution.outputReserve, 256)
        XCTAssertEqual(resolution.maximumOutputTokens, 256)
        XCTAssertEqual(resolution.framingReserve, 128)
        XCTAssertEqual(resolution.modelInputAllowance, 616)

        // budget:
        // effective = min(16384, 616) = 616
        // utf8 = min(65536, 616 * 4 = 2464) = 2464
        // utf16 = min(65536, 2464) = 2464
        // history = 60
        XCTAssertEqual(resolution.budget.maximumEstimatedInputTokens, 616)
        XCTAssertEqual(resolution.budget.maximumUTF8Bytes, 2464)
        XCTAssertEqual(resolution.budget.maximumUTF16Units, 2464)
        XCTAssertEqual(resolution.budget.maximumHistoryMessages, 60)
    }

    /// Tests exact maximum capacity limit (2,000,000 tokens).
    func testExactMaximumCapacity2000000() throws {
        let capacity = NativeModelContextCapacity(limit: NativeModelContextCapacity.maximumLimit, provenance: .advertised)
        XCTAssertEqual(capacity.limit, 2_000_000)

        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity)

        XCTAssertEqual(resolution.capacity, capacity)
        XCTAssertEqual(resolution.capacity.provenance, .advertised)

        // limit 2,000,000:
        // outputReserve = min(2048, max(256, 500000)) = 2048
        // framingReserve = min(2048, max(128, 250000)) = 2048
        // modelInputAllowance = 2000000 - 2048 - 2048 = 1995904
        XCTAssertEqual(resolution.outputReserve, 2048)
        XCTAssertEqual(resolution.maximumOutputTokens, 2048)
        XCTAssertEqual(resolution.framingReserve, 2048)
        XCTAssertEqual(resolution.modelInputAllowance, 1_995_904)

        // budget is strictly capped by nativeDefault:
        // effective = min(16384, 1995904) = 16384
        // utf8 = min(65536, 16384 * 4 = 65536) = 65536
        // utf16 = min(65536, 65536) = 65536
        // history = 60
        XCTAssertEqual(resolution.budget.maximumEstimatedInputTokens, 16_384)
        XCTAssertEqual(resolution.budget.maximumUTF8Bytes, 65_536)
        XCTAssertEqual(resolution.budget.maximumUTF16Units, 65_536)
        XCTAssertEqual(resolution.budget.maximumHistoryMessages, 60)
    }

    // MARK: - Identity and Provenance Preservation

    /// Tests that capacity provenance (.manual, .advertised, .fallback) and identity are preserved.
    func testCapacityProvenanceIdentityPreserved() throws {
        for provenance in [NativeModelContextCapacityProvenance.manual, .advertised, .fallback] {
            let capacity = NativeModelContextCapacity(limit: 4096, provenance: provenance)
            let resolution = try NativeChatContextBudgetPolicy.resolve(capacity)
            XCTAssertEqual(resolution.capacity.limit, 4096)
            XCTAssertEqual(resolution.capacity.provenance, provenance)
            XCTAssertEqual(resolution.capacity, capacity)
        }
    }

    // MARK: - Out of Range and Extreme Values

    /// Tests that invalid, out-of-range, and extreme integer values throw invalidBudget without overflow or silent reset.
    func testInvalidOutOfRangeAndExtremeValuesThrow() {
        let invalidLimits = [
            Int.min,
            Int.min + 1,
            -100_000,
            -1,
            0,
            1,
            999, // NativeModelContextCapacity.minimumLimit - 1
            2_000_001, // NativeModelContextCapacity.maximumLimit + 1
            5_000_000,
            Int.max - 1,
            Int.max
        ]

        for invalidLimit in invalidLimits {
            let capacity = NativeModelContextCapacity(limit: invalidLimit, provenance: .manual)
            XCTAssertThrowsError(try NativeChatContextBudgetPolicy.resolve(capacity), "Expected throw for limit \(invalidLimit)") { error in
                guard let planningError = error as? NativeChatContextPlanningError else {
                    XCTFail("Expected NativeChatContextPlanningError but got \(error) for limit \(invalidLimit)")
                    return
                }
                XCTAssertEqual(planningError, .invalidBudget)
            }
        }
    }

    // MARK: - Reserve and Allowance Invariants

    /// Tests arithmetic invariants across the supported range of context limits:
    /// - outputReserve + framingReserve + modelInputAllowance == limit
    /// - maximumOutputTokens == outputReserve
    /// - 256 <= outputReserve <= 2048
    /// - 128 <= framingReserve <= 2048
    /// - modelInputAllowance >= 616
    func testReserveInputInvariantsAcrossSmallAndLargeCapacities() throws {
        let sampleLimits = [
            1000, 1023, 1024, 2000, 4096, 8191, 8192, 10000, 16383, 16384,
            20479, 20480, 22528, 50000, 100000, 1000000, 2000000
        ]

        for limit in sampleLimits {
            let capacity = NativeModelContextCapacity(limit: limit, provenance: .manual)
            let res = try NativeChatContextBudgetPolicy.resolve(capacity)

            XCTAssertEqual(res.outputReserve + res.framingReserve + res.modelInputAllowance, limit,
                           "Sum of reserves and allowance must exactly equal limit for \(limit)")
            XCTAssertEqual(res.maximumOutputTokens, res.outputReserve)
            XCTAssertGreaterThanOrEqual(res.outputReserve, 256)
            XCTAssertLessThanOrEqual(res.outputReserve, 2048)
            XCTAssertGreaterThanOrEqual(res.framingReserve, 128)
            XCTAssertLessThanOrEqual(res.framingReserve, 2048)
            XCTAssertGreaterThanOrEqual(res.modelInputAllowance, 616)
        }
    }

    // MARK: - Transition and Clamp Boundaries

    /// Tests transition boundaries for clamping outputReserve, framingReserve, and effectiveEstimatedInputTokens:
    /// - limit 1023 vs 1024 (outputReserve = min(2048, max(256, limit/4)): 1023/4 = 255 -> 256; 1024/4 = 256)
    /// - limit 8191 vs 8192 (outputReserve: 8191/4 = 2047; 8192/4 = 2048)
    /// - limit 16383 vs 16384 (framingReserve: 16383/8 = 2047; 16384/8 = 2048)
    /// - limit 20479 vs 20480 (allowance reaches 16384; effective cap reached)
    func testClampTransitionsForReservesAndEffectiveCap() throws {
        // Output reserve clamp transition at lower bound
        let res1023 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 1023, provenance: .manual))
        XCTAssertEqual(res1023.outputReserve, 256)
        XCTAssertEqual(res1023.framingReserve, 128)
        XCTAssertEqual(res1023.modelInputAllowance, 1023 - 256 - 128)

        let res1024 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 1024, provenance: .manual))
        XCTAssertEqual(res1024.outputReserve, 256)
        XCTAssertEqual(res1024.framingReserve, 128)
        XCTAssertEqual(res1024.modelInputAllowance, 1024 - 256 - 128)

        // Output reserve clamp transition at upper bound
        let res8191 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 8191, provenance: .manual))
        XCTAssertEqual(res8191.outputReserve, 2047)

        let res8192 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 8192, provenance: .manual))
        XCTAssertEqual(res8192.outputReserve, 2048)

        let res8196 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 8196, provenance: .manual))
        XCTAssertEqual(res8196.outputReserve, 2048)

        // Framing reserve clamp transition at upper bound
        let res16383 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 16383, provenance: .manual))
        XCTAssertEqual(res16383.framingReserve, 2047)

        let res16384 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 16384, provenance: .manual))
        XCTAssertEqual(res16384.framingReserve, 2048)

        let res16392 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 16392, provenance: .manual))
        XCTAssertEqual(res16392.framingReserve, 2048)

        // Effective estimated input tokens cap transition at 20,479 vs 20,480
        // At 20479: allowance = 20479 - 2048 - 2048 = 16383 (< 16384)
        let res20479 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 20479, provenance: .manual))
        XCTAssertEqual(res20479.modelInputAllowance, 16_383)
        XCTAssertEqual(res20479.budget.maximumEstimatedInputTokens, 16_383)
        XCTAssertEqual(res20479.budget.maximumUTF8Bytes, 16_383 * 4) // 65532
        XCTAssertEqual(res20479.budget.maximumUTF16Units, 16_383 * 4)

        // At 20480: allowance = 20480 - 2048 - 2048 = 16384 (reaches 16384 native cap)
        let res20480 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 20480, provenance: .manual))
        XCTAssertEqual(res20480.modelInputAllowance, 16_384)
        XCTAssertEqual(res20480.budget.maximumEstimatedInputTokens, 16_384)
        XCTAssertEqual(res20480.budget.maximumUTF8Bytes, 65_536)
        XCTAssertEqual(res20480.budget.maximumUTF16Units, 65_536)

        // At 20481: allowance = 16385, but effective budget remains capped at 16384
        let res20481 = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 20481, provenance: .manual))
        XCTAssertEqual(res20481.modelInputAllowance, 16_385)
        XCTAssertEqual(res20481.budget.maximumEstimatedInputTokens, 16_384)
        XCTAssertEqual(res20481.budget.maximumUTF8Bytes, 65_536)
        XCTAssertEqual(res20481.budget.maximumUTF16Units, 65_536)
    }

    // MARK: - Native Caps Enforcement

    /// Tests that capacities larger than 20,480 do not inflate the budget beyond native default limits.
    func testNativeCapsPreventExceedingNativeRuntimeLimits() throws {
        let largeLimits = [22_528, 50_000, 100_000, 500_000, 1_000_000, 2_000_000]

        for limit in largeLimits {
            let capacity = NativeModelContextCapacity(limit: limit, provenance: .advertised)
            let res = try NativeChatContextBudgetPolicy.resolve(capacity)

            XCTAssertEqual(res.budget.maximumEstimatedInputTokens, NativeChatContextBudget.nativeDefault.maximumEstimatedInputTokens)
            XCTAssertEqual(res.budget.maximumEstimatedInputTokens, 16_384)
            XCTAssertEqual(res.budget.maximumUTF8Bytes, NativeChatContextBudget.nativeDefault.maximumUTF8Bytes)
            XCTAssertEqual(res.budget.maximumUTF8Bytes, 65_536)
            XCTAssertEqual(res.budget.maximumUTF16Units, NativeChatContextBudget.nativeDefault.maximumUTF16Units)
            XCTAssertEqual(res.budget.maximumUTF16Units, 65_536)
            XCTAssertEqual(res.budget.maximumHistoryMessages, NativeChatContextBudget.nativeDefault.maximumHistoryMessages)
            XCTAssertEqual(res.budget.maximumHistoryMessages, 60)
        }
    }

    // MARK: - Prompt & History Accounting in fits()

    /// Tests that fits() correctly accounts for empty history and combined prompt + history messages.
    func testPromptAndHistoryCombinedAccounting() throws {
        let resolution = try NativeChatContextBudgetPolicy.resolve(nil)
        let budget = resolution.budget

        // Empty history is legitimate
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: [], prompt: "Hello world", budget: budget))

        // Single history message
        let history1 = [
            NativeChatHistoryMessage(role: .user, content: "What is 2+2?")
        ]
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: history1, prompt: "Answer briefly", budget: budget))

        // Multiple turns
        let history2 = [
            NativeChatHistoryMessage(role: .user, content: "First turn"),
            NativeChatHistoryMessage(role: .assistant, content: "First response"),
            NativeChatHistoryMessage(role: .user, content: "Second turn"),
            NativeChatHistoryMessage(role: .assistant, content: "Second response")
        ]
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: history2, prompt: "Third turn prompt", budget: budget))
    }

    // MARK: - Unicode Bytes vs UTF16 Units

    /// Tests that fits() evaluates UTF-8 bytes and UTF-16 code units independently.
    func testUnicodeBytesVsUTF16UnitsEvaluation() throws {
        // Japanese: each character is 3 UTF-8 bytes but only 1 UTF-16 code unit
        let cjk = "日本語" // 9 UTF-8 bytes, 3 UTF-16 units
        XCTAssertEqual(cjk.utf8.count, 9)
        XCTAssertEqual(cjk.utf16.count, 3)

        // Emoji: 4 UTF-8 bytes, 2 UTF-16 code units (surrogate pair)
        let emoji = "🚀"
        XCTAssertEqual(emoji.utf8.count, 4)
        XCTAssertEqual(emoji.utf16.count, 2)

        // Budget where UTF-8 bytes limit is restrictive:
        // bytes: 10, units: 20, tokens: 10, messages: 5
        let utf8ConstrainedBudget = try NativeChatContextBudget(
            maximumHistoryMessages: 5,
            maximumUTF8Bytes: 10,
            maximumUTF16Units: 20,
            maximumEstimatedInputTokens: 10
        )

        // "日本語" has 9 bytes <= 10 and 3 units <= 20 -> fits
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: [], prompt: cjk, budget: utf8ConstrainedBudget))

        // "日本語!" has 10 bytes <= 10 -> fits
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: [], prompt: cjk + "!", budget: utf8ConstrainedBudget))

        // "日本語!!" has 11 bytes > 10 -> does not fit, even though UTF16 is 5 <= 20
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: [], prompt: cjk + "!!", budget: utf8ConstrainedBudget))

        // Budget where UTF-16 units limit is restrictive:
        // bytes: 50, units: 4, tokens: 15, messages: 5
        let utf16ConstrainedBudget = try NativeChatContextBudget(
            maximumHistoryMessages: 5,
            maximumUTF8Bytes: 50,
            maximumUTF16Units: 4,
            maximumEstimatedInputTokens: 15
        )

        // "🚀" (2 units) fits
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: [], prompt: "🚀", budget: utf16ConstrainedBudget))
        // "🚀🚀" (4 units, 8 bytes) fits
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: [], prompt: "🚀🚀", budget: utf16ConstrainedBudget))
        // "🚀🚀🚀" (6 units > 4, but only 12 bytes <= 50) does not fit
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: [], prompt: "🚀🚀🚀", budget: utf16ConstrainedBudget))
    }

    // MARK: - Exact Boundary and One-Unit Overflow

    /// Tests exact boundary satisfaction and one-unit overflow across all 4 dimensions:
    /// history count, UTF-8 bytes, UTF-16 code units, and estimated input tokens.
    func testExactBoundariesAndOneUnitOverflowAcrossAllDimensions() throws {
        // 1. History message count boundary
        let historyBudget = try NativeChatContextBudget(
            maximumHistoryMessages: 3,
            maximumUTF8Bytes: 1000,
            maximumUTF16Units: 1000,
            maximumEstimatedInputTokens: 250
        )
        let threeMessages = [
            NativeChatHistoryMessage(role: .user, content: "1"),
            NativeChatHistoryMessage(role: .assistant, content: "2"),
            NativeChatHistoryMessage(role: .user, content: "3")
        ]
        let fourMessages = threeMessages + [NativeChatHistoryMessage(role: .assistant, content: "4")]

        // 3 messages fits exactly
        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: threeMessages, prompt: "p", budget: historyBudget))
        // 4 messages (3 + 1) fails
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: fourMessages, prompt: "p", budget: historyBudget))

        // 2. UTF-8 bytes exact boundary and one-byte overflow
        let bytesBudget = try NativeChatContextBudget(
            maximumHistoryMessages: 5,
            maximumUTF8Bytes: 20,
            maximumUTF16Units: 100,
            maximumEstimatedInputTokens: 10
        )
        let exact20BytesPrompt = String(repeating: "a", count: 20)
        let overflow21BytesPrompt = String(repeating: "a", count: 21)

        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: [], prompt: exact20BytesPrompt, budget: bytesBudget))
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: [], prompt: overflow21BytesPrompt, budget: bytesBudget))

        // 3. UTF-16 units exact boundary and one-unit overflow
        let unitsBudget = try NativeChatContextBudget(
            maximumHistoryMessages: 5,
            maximumUTF8Bytes: 200,
            maximumUTF16Units: 25,
            maximumEstimatedInputTokens: 50
        )
        let exact25UnitsPrompt = String(repeating: "x", count: 25)
        let overflow26UnitsPrompt = String(repeating: "x", count: 26)

        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: [], prompt: exact25UnitsPrompt, budget: unitsBudget))
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: [], prompt: overflow26UnitsPrompt, budget: unitsBudget))

        // 4. Estimated tokens exact boundary: estimatedInputTokens = (exactUTF8Bytes + 3) / 4
        // For maximumEstimatedInputTokens: 10, max UTF-8 bytes for 10 tokens is 40 (since (40+3)/4 = 10; (41+3)/4 = 11).
        let tokensBudget = try NativeChatContextBudget(
            maximumHistoryMessages: 5,
            maximumUTF8Bytes: 100,
            maximumUTF16Units: 100,
            maximumEstimatedInputTokens: 10
        )
        let exact10TokensPrompt = String(repeating: "b", count: 40) // 40 bytes -> (40+3)/4 = 10 tokens
        let overflow11TokensPrompt = String(repeating: "b", count: 41) // 41 bytes -> (41+3)/4 = 11 tokens

        XCTAssertTrue(NativeChatContextBudgetPolicy.fits(history: [], prompt: exact10TokensPrompt, budget: tokensBudget))
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: [], prompt: overflow11TokensPrompt, budget: tokensBudget))
    }

    // MARK: - Tiny Budget / Prompt Too Large

    /// Tests that a tiny budget returns false when the prompt alone cannot fit, even with empty history.
    func testTinyBudgetFailsWhenPromptAloneCannotFit() throws {
        let tinyBudget = try NativeChatContextBudget(
            maximumHistoryMessages: 5,
            maximumUTF8Bytes: 10,
            maximumUTF16Units: 10,
            maximumEstimatedInputTokens: 5
        )

        let oversizedPrompt = "This prompt has well over ten bytes and will not fit."
        XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: [], prompt: oversizedPrompt, budget: tinyBudget))
    }

    // MARK: - Resolution Equality & Sendability

    /// Tests that Resolution behaves as a value type (Equatable, Sendable).
    func testResolutionEquality() throws {
        let resA = try NativeChatContextBudgetPolicy.resolve(nil)
        let resB = try NativeChatContextBudgetPolicy.resolve(nil)
        XCTAssertEqual(resA, resB)

        let resManual = try NativeChatContextBudgetPolicy.resolve(NativeModelContextCapacity(limit: 16_384, provenance: .manual))
        // Same limit but different provenance (.manual vs .fallback)
        XCTAssertNotEqual(resA, resManual)
    }
}
