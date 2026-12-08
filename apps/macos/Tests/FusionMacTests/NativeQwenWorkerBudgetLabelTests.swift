import SwiftUI
import XCTest
@testable import FusionMac

final class NativeQwenWorkerBudgetLabelTests: XCTestCase {

    func testLiveConfirmedWorkerBudgetLine() throws {
        let confirmedPolicy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .advertised),
            purpose: .conversation
        )
        let budget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .liveConfirmed,
            advertisedContextLimit: 32_768,
            confirmedContextLimit: 32_768,
            resolution: confirmedPolicy
        )

        XCTAssertEqual(budget.evidence, .liveConfirmed)
        XCTAssertEqual(budget.effectiveInputTokens, 16_384)

        let line = NativeQwenWorkerBudgetLabel.line(for: budget)
        XCTAssertEqual(line, "Qwen worker input: 16384 tokens / Live verified")
        XCTAssertEqual(NativeQwenWorkerBudgetLabel.foregroundStyle(for: budget), Spectrum.success)
    }

    func testServerAdvertisedWorkerBudgetLine() throws {
        let fallbackPolicy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 16_384, provenance: .fallback),
            purpose: .conversation
        )
        let budget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .serverAdvertised,
            advertisedContextLimit: 32_768,
            confirmedContextLimit: nil,
            resolution: fallbackPolicy
        )

        XCTAssertEqual(budget.evidence, .serverAdvertised)
        XCTAssertEqual(budget.effectiveInputTokens, 6_144)

        let line = NativeQwenWorkerBudgetLabel.line(for: budget)
        XCTAssertEqual(line, "Qwen worker input: 6144 tokens / Verify recommended")
        XCTAssertEqual(NativeQwenWorkerBudgetLabel.foregroundStyle(for: budget), Spectrum.warning)
    }

    func testConservativeFallbackWorkerBudgetLine() throws {
        let fallbackPolicy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 16_384, provenance: .fallback),
            purpose: .conversation
        )
        let budget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .conservativeFallback,
            advertisedContextLimit: nil,
            confirmedContextLimit: nil,
            resolution: fallbackPolicy
        )

        XCTAssertEqual(budget.evidence, .conservativeFallback)
        XCTAssertEqual(budget.effectiveInputTokens, 6_144)

        let line = NativeQwenWorkerBudgetLabel.line(for: budget)
        XCTAssertEqual(line, "Qwen worker input: 6144 tokens / Conservative")
        XCTAssertEqual(NativeQwenWorkerBudgetLabel.foregroundStyle(for: budget), Spectrum.secondary)
    }

    func testArbitraryWorkerBudgetLinesArePureAndDeterministic() throws {
        let policy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 16_384, provenance: .fallback),
            purpose: .conversation
        )

        let confirmedBudget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .liveConfirmed,
            advertisedContextLimit: 65_536,
            confirmedContextLimit: 65_536,
            resolution: policy
        )
        XCTAssertEqual(
            NativeQwenWorkerBudgetLabel.line(for: confirmedBudget),
            "Qwen worker input: \(policy.budget.maximumEstimatedInputTokens) tokens / Live verified"
        )

        let advertisedBudget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .serverAdvertised,
            advertisedContextLimit: 65_536,
            confirmedContextLimit: nil,
            resolution: policy
        )
        XCTAssertEqual(
            NativeQwenWorkerBudgetLabel.line(for: advertisedBudget),
            "Qwen worker input: \(policy.budget.maximumEstimatedInputTokens) tokens / Verify recommended"
        )

        let conservativeBudget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .conservativeFallback,
            advertisedContextLimit: nil,
            confirmedContextLimit: nil,
            resolution: policy
        )
        XCTAssertEqual(
            NativeQwenWorkerBudgetLabel.line(for: conservativeBudget),
            "Qwen worker input: \(policy.budget.maximumEstimatedInputTokens) tokens / Conservative"
        )
    }

    @MainActor
    func testViewBodyRendersWithoutCrash() throws {
        let fallbackPolicy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 16_384, provenance: .fallback),
            purpose: .conversation
        )
        let budget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .liveConfirmed,
            advertisedContextLimit: 32_768,
            confirmedContextLimit: 32_768,
            resolution: fallbackPolicy
        )

        let label = NativeQwenWorkerBudgetLabel(budget: budget)
        _ = label.body
    }

    @MainActor
    func testViewBodyRendersAllEvidenceStatesWithoutCrash() throws {
        let confirmedPolicy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .advertised),
            purpose: .conversation
        )
        let fallbackPolicy = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 16_384, provenance: .fallback),
            purpose: .conversation
        )

        let liveBudget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .liveConfirmed,
            advertisedContextLimit: 32_768,
            confirmedContextLimit: 32_768,
            resolution: confirmedPolicy
        )
        XCTAssertEqual(liveBudget.evidence, .liveConfirmed)
        let liveLine = NativeQwenWorkerBudgetLabel.line(for: liveBudget)
        XCTAssertEqual(liveLine, "Qwen worker input: 16384 tokens / Live verified")
        XCTAssertTrue(liveLine.hasSuffix("Live verified"))

        let advertisedBudget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .serverAdvertised,
            advertisedContextLimit: 32_768,
            confirmedContextLimit: nil,
            resolution: fallbackPolicy
        )
        XCTAssertEqual(advertisedBudget.evidence, .serverAdvertised)
        let advertisedLine = NativeQwenWorkerBudgetLabel.line(for: advertisedBudget)
        XCTAssertEqual(advertisedLine, "Qwen worker input: 6144 tokens / Verify recommended")
        XCTAssertTrue(advertisedLine.hasSuffix("Verify recommended"))

        let conservativeBudget = NativeQwenContextNegotiation.WorkerBudget(
            evidence: .conservativeFallback,
            advertisedContextLimit: nil,
            confirmedContextLimit: nil,
            resolution: fallbackPolicy
        )
        XCTAssertEqual(conservativeBudget.evidence, .conservativeFallback)
        let conservativeLine = NativeQwenWorkerBudgetLabel.line(for: conservativeBudget)
        XCTAssertEqual(conservativeLine, "Qwen worker input: 6144 tokens / Conservative")
        XCTAssertTrue(conservativeLine.hasSuffix("Conservative"))

        for budget in [liveBudget, advertisedBudget, conservativeBudget] {
            let label = NativeQwenWorkerBudgetLabel(budget: budget)
            _ = label.body
        }
    }
}
