import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeContextCapacityPresentationTests: XCTestCase {
    private let model = "SP-qwen3.8:27b"
    private let endpoint = "http://127.0.0.1:31031/v1"

    func testUnverifiedChooserShowsActualPlanningBudgetAndTarget() {
        let presentation = ChatModelChooserPresentation(
            provider: .litellm,
            connection: .init(kind: .litellm, baseURL: endpoint, modelID: model, customContextLimit: 131_072),
            chosen: model, catalog: nil, loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false
        )
        XCTAssertTrue(presentation.planning.contains("Fusion input budget: 16,384 estimated tokens until verified."))
        XCTAssertTrue(presentation.planning.contains("Server token counts use different accounting"))
        XCTAssertFalse(presentation.planning.contains(" of 131,072"))
    }

    func testDetailsDistinguishUnverifiedAndVerifiedPlanning() throws {
        let configured = NativeModelContextCapacity(limit: 131_072, provenance: .manual)
        let proof = try NativeModelContextLiveProof(kind: .litellm, baseURL: endpoint, modelID: model,
            serverObservedInputTokens: 122_880, requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
        let verified = configured.applying(liveProof: proof, kind: .litellm, baseURL: endpoint, modelID: model)
        for (capacity, label) in [(configured, "Not verified"), (verified, "Verified for this route")] {
            let resolution = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
            let accounting = NativeChatContextAccounting.notPlanned(reason: .projectionMismatch,
                dispatch: .init(requestID: "fixture", providerID: "litellm", modelID: model),
                capacityPolicy: resolution)
            let details = try XCTUnwrap(ChatContextStatusPresentation(accounting: accounting)).details
            XCTAssertTrue(details.contains(.init(label: "Context verification", value: label)))
            XCTAssertTrue(details.contains(.init(label: "Planning input budget",
                value: "\(resolution.budget.maximumEstimatedInputTokens.formatted()) estimated tokens")))
        }
    }

    func testVerifiedChooserShowsExpandedPlanningBudget() throws {
        let proof = try NativeModelContextLiveProof(kind: .litellm, baseURL: endpoint, modelID: model,
            serverObservedInputTokens: 122_880, requestedOutputTokens: 8_192, preservedBoundaryMarkers: true)
        let capacity = NativeModelContextCapacity(limit: 131_072, provenance: .manual)
            .applying(liveProof: proof, kind: .litellm, baseURL: endpoint, modelID: model)
        let presentation = ChatModelChooserPresentation(provider: .litellm,
            connection: .init(kind: .litellm, baseURL: endpoint, modelID: model, customContextLimit: 131_072),
            chosen: model, catalog: nil, loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false,
            effectiveContextCapacity: capacity)
        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
        XCTAssertTrue(presentation.planning.contains("\(resolution.budget.maximumEstimatedInputTokens.formatted()) estimated tokens"))
        XCTAssertGreaterThan(resolution.budget.maximumEstimatedInputTokens, 16_384)
        XCTAssertTrue(presentation.planning.contains("Verified for this route"))
        XCTAssertTrue(presentation.context.contains("Verified for this route"))
        XCTAssertTrue(presentation.output.contains("\(resolution.maximumOutputTokens.formatted()) tokens requested"))
        XCTAssertFalse(presentation.planning.contains("until verified"))
        XCTAssertTrue(presentation.canVerifyContextCapacity)
    }

    func testQwen4PickerOffersVerifyControlForExactAliasOnly() {
        let route = NativeModelConnection(kind: .litellm, baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.qwen4ModelID, customContextLimit: 131_072)
        let exact = ChatModelChooserPresentation(provider: .litellm,
            connection: route, chosen: NativeQwenContextNegotiation.qwen4ModelID,
            catalog: nil, loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        XCTAssertTrue(exact.canVerifyContextCapacity)
        let unrelated = ChatModelChooserPresentation(provider: .litellm,
            connection: route, chosen: "SP-qwen4:35b-copy",
            catalog: nil, loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        XCTAssertFalse(unrelated.canVerifyContextCapacity)
    }

    func testLocalContextPolicyGetsFiniteTenMinuteDefault() throws {
        let provider = NativeLocalModelProvider(kind: .litellm, providerId: "litellm", modelId: model, baseUrl: endpoint)
        let resolution = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 131_072, provenance: .manual), purpose: .conversation)
        let policy = try NativeRuntimeContextPolicy(resolution: resolution)
        XCTAssertEqual(try NativeRuntimeGenerateRequest(prompt: "synthetic", provider: provider,
            maximumOutputTokens: resolution.maximumOutputTokens, contextPolicy: policy).timeout, .seconds(600))
        XCTAssertEqual(try NativeRuntimeGenerateRequest(prompt: "synthetic", provider: provider).timeout, .seconds(120))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "synthetic", provider: provider,
            timeout: .seconds(601), maximumOutputTokens: resolution.maximumOutputTokens, contextPolicy: policy))
    }
}
