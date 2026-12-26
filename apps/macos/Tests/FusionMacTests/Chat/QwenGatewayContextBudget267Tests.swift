import XCTest
@testable import FusionMac

final class QwenGatewayContextBudget267Tests: XCTestCase {
    private func measured(_ limit: Int, kind: NativeLocalProviderKind = .litellm,
                          model: String = "example-legacy-qwen3.8:27b") throws -> NativeModelContextCapacity {
        let endpoint = "http://127.0.0.1:31031/v1"
        let proof = try NativeModelContextLiveProof(kind: kind, baseURL: endpoint, modelID: model,
            serverObservedInputTokens: limit - 8192, requestedOutputTokens: 8192,
            preservedBoundaryMarkers: true)
        return NativeModelContextCapacity(limit: limit, provenance: .manual).applying(
            liveProof: proof, kind: kind, baseURL: endpoint, modelID: model)
    }

    func testMeasuredQwenBudgetReservesGatewayThreeByteEstimateWithoutChangingProof() throws {
        for (limit, tokens, bytes) in [(131072, 69795, 279180), (130528, 69485, 277940)] {
            let capacity = try measured(limit)
            let result = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation, providerMaximumOutputTokens: 8192)
            XCTAssertEqual(result.capacity.provenContextLimit, limit)
            XCTAssertEqual(result.capacity.source, .liveProven)
            XCTAssertEqual(result.maximumOutputTokens, 8192)
            XCTAssertEqual(result.budget.maximumEstimatedInputTokens, tokens)
            XCTAssertEqual(result.budget.maximumUTF8Bytes, bytes)
            XCTAssertEqual(result.budget.maximumUTF16Units, bytes)
            XCTAssertFalse(NativeChatContextBudgetPolicy.fits(history: [],
                prompt: String(repeating: "x", count: bytes + 1), budget: result.budget))
            XCTAssertTrue(capacity.hasLiveProof(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
                modelID: "example-legacy-qwen3.8:27b", requestedOutputTokens: 8192))
            XCTAssertTrue(capacity.hasLiveProof(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
                modelID: "example-legacy-qwen3.8:27b", requestedOutputTokens: 4096))
        }
    }

    func testOtherMeasuredRoutesKeepTheirExistingEstimate() throws {
        for (kind, model) in [(NativeLocalProviderKind.custom, "example-legacy-qwen3.8:27b"),
                              (.litellm, "other-model")] {
            let result = try NativeChatContextBudgetPolicy.resolve(measured(131072, kind: kind, model: model),
                purpose: .conversation, providerMaximumOutputTokens: 8192)
            XCTAssertEqual(result.budget.maximumEstimatedInputTokens, 93060)
            XCTAssertEqual(result.budget.maximumUTF8Bytes, 372240)
        }
    }

    func testManualAndAdvertisedQwenTargetsRemainConservative() throws {
        for provenance in [NativeModelContextCapacityProvenance.manual, .advertised] {
            let result = try NativeChatContextBudgetPolicy.resolve(
                .init(limit: 131072, provenance: provenance), purpose: .conversation, providerMaximumOutputTokens: 8192)
            XCTAssertEqual(result.budget.maximumEstimatedInputTokens, 16384)
            XCTAssertEqual(result.budget.maximumUTF8Bytes, 65536)
        }
    }
}
