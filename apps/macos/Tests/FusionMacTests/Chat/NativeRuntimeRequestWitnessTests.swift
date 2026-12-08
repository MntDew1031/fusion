import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeRuntimeRequestWitnessTests: XCTestCase {
    func testWireWitnessRequiresExactNonContentFieldsAndBounds() throws {
        let original: [String: Any] = [
            "type": "request-witness", "requestId": "owned", "version": 1,
            "stage": "transport-responded", "invocation": 1, "receiptCount": 14, "copies": 1
        ]
        XCTAssertEqual(try decode(original).requestWitness,
                       try NativeRuntimeRequestWitness(invocation: 1, receiptCount: 14))
        for key in original.keys {
            var candidate = original
            candidate.removeValue(forKey: key)
            XCTAssertThrowsError(try decode(candidate), "Missing \(key)")
            candidate = original; candidate[key] = NSNull()
            XCTAssertThrowsError(try decode(candidate), "Null \(key)")
        }
        for key in ["apiKey", "text", "url", "path", "hash"] {
            var candidate = original; candidate[key] = "private-sentinel"
            XCTAssertThrowsError(try decode(candidate))
        }
        for (key, invalid) in [
            ("version", 2), ("copies", 0), ("copies", 2),
            ("invocation", 0), ("invocation", 146), ("receiptCount", 0), ("receiptCount", 513)
        ] {
            var candidate = original; candidate[key] = invalid
            XCTAssertThrowsError(try decode(candidate))
        }
        for invalid in [true, "1", 1.5] as [Any] {
            var candidate = original; candidate["invocation"] = invalid
            XCTAssertThrowsError(try decode(candidate))
        }
        var prepared = original; prepared["stage"] = "prepared"
        XCTAssertThrowsError(try decode(prepared), "Preparation is not an HTTP response")
    }

    func testWitnessBoundCoversBothToolBudgetsAndFinalResponse() throws {
        let maximum = NativeWorkspaceToolLimits.maximumCalls + NativeBrowserToolLimits.maximumCalls + 1
        XCTAssertEqual(maximum, 145)
        XCTAssertEqual(NativeChatToolHistory.maximumRecordsPerExecution + 1, maximum)
        func frame(_ invocation: Int) throws -> NativeRuntimeRequestWitness? {
            try decode(["type": "request-witness", "requestId": "owned", "version": 1,
                "stage": "transport-responded", "invocation": invocation, "receiptCount": 512, "copies": 1]).requestWitness
        }
        XCTAssertEqual(try frame(109)?.invocation, 109)
        XCTAssertEqual(try frame(maximum)?.invocation, 145)
        XCTAssertThrowsError(try frame(maximum + 1))
    }

    func testRequestExpectationUsesValidatedAssistantSlotAndIsInertMetadata() throws {
        let policy = try policy()
        let expectation = NativeRuntimeCriticalStateExpectation(version: 1, historyIndex: 0, receiptCount: 14)
        let request = try NativeRuntimeGenerateRequest(prompt: "Continue",
            history: [.init(role: .assistant, content: "synthetic-critical-states")],
            provider: .developerDefault, maximumOutputTokens: policy.outputReserveTokens,
            contextPolicy: policy, criticalStateExpectation: expectation)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(
            with: NativeRuntimeWireCodec.generate(request)) as? [String: Any])
        let encoded = try XCTUnwrap(wire["criticalStateExpectation"] as? [String: Int])
        XCTAssertEqual(encoded, ["version": 1, "historyIndex": 0, "receiptCount": 14])
        let invalidHistories: [[NativeChatHistoryMessage]] = [
            [], [.init(role: .user, content: "synthetic-critical-states")]
        ]
        for history in invalidHistories {
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Continue", history: history,
                provider: .developerDefault, maximumOutputTokens: policy.outputReserveTokens,
                contextPolicy: policy, criticalStateExpectation: expectation))
        }
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Summary",
            history: request.history, provider: .developerDefault,
            inferenceProfile: .contextSummary, criticalStateExpectation: expectation))
        let unmarked = try NativeRuntimeGenerateRequest(prompt: "Marker-like text", history: request.history,
            provider: .developerDefault, maximumOutputTokens: policy.outputReserveTokens, contextPolicy: policy)
        XCTAssertNil(unmarked.criticalStateExpectation)
    }

    func testOwnedLedgerRejectsUnrequestedReplayedMismatchedAndLateWitnesses() throws {
        let expectation = NativeRuntimeCriticalStateExpectation(version: 1, historyIndex: 0, receiptCount: 14)
        let ledger = NativeRuntimeContextAccounting(requestID: "original", policy: try policy(),
            criticalStateExpectation: expectation)
        let first = try NativeRuntimeRequestWitness(invocation: 1, receiptCount: 14)
        XCTAssertThrowsError(try NativeRuntimeContextAccounting(requestID: "other", policy: try policy())
            .record(witness: first))
        XCTAssertThrowsError(try ledger.record(witness: .init(invocation: 2, receiptCount: 14)))
        XCTAssertThrowsError(try ledger.record(witness: .init(invocation: 1, receiptCount: 13)))
        try ledger.record(witness: first)
        let before = ledger.snapshot
        XCTAssertThrowsError(try ledger.record(witness: first))
        XCTAssertEqual(ledger.snapshot, before)
        try ledger.record(witness: .init(invocation: 2, receiptCount: 14))
        XCTAssertEqual(before.requestWitness, first, "Prior snapshots stay immutable")
        try ledger.record(settlement: .init(charges: [], cleanupConfirmed: true))
        XCTAssertThrowsError(try ledger.record(witness: .init(invocation: 3, receiptCount: 14)))
        ledger.freeze()
        XCTAssertEqual(ledger.snapshot.requestWitness?.invocation, 2)
        XCTAssertThrowsError(try ledger.record(witness: .init(invocation: 3, receiptCount: 14)))
    }

    func testMissingWitnessNeverMeansNoRequestWasSentAndForeignSnapshotIsHidden() throws {
        let accounting = NativeChatContextAccounting.notPlanned(reason: .projectionMismatch,
            dispatch: .init(requestID: "original", providerID: "private-server", modelID: "origin-model"))
        let ledger = NativeRuntimeContextAccounting(requestID: "original", policy: try policy(),
            criticalStateExpectation: .init(version: 1, historyIndex: 0, receiptCount: 14))
        ledger.freeze()
        let missing = try XCTUnwrap(ChatContextStatusPresentation(accounting: accounting, runtime: ledger.snapshot))
        XCTAssertTrue(missing.details.contains(.init(label: "Request evidence",
            value: "No HTTP response witnessed; sending is uncertain")))
        let stopped = try XCTUnwrap(ChatContextStatusPresentation(accounting: nil, runtime: ledger.snapshot))
        XCTAssertEqual(stopped.details, missing.details.filter {
            ["Critical tool states", "Request evidence", "Backend receipt"].contains($0.label)
        })
        let other = NativeRuntimeContextAccounting(requestID: "other", policy: try policy(),
            criticalStateExpectation: .init(version: 1, historyIndex: 0, receiptCount: 14))
        try other.record(witness: .init(invocation: 1, receiptCount: 14))
        let foreign = try XCTUnwrap(ChatContextStatusPresentation(accounting: accounting, runtime: other.snapshot))
        XCTAssertFalse(foreign.details.contains { $0.label == "Critical tool states" })
        let current = NativeChatContextAccounting.notPlanned(reason: .projectionMismatch,
            dispatch: .init(requestID: "other", providerID: "private-server", modelID: "origin-model"))
        let matched = try XCTUnwrap(ChatContextStatusPresentation(accounting: current, runtime: other.snapshot))
        XCTAssertTrue(matched.details.contains(.init(label: "Backend receipt", value: "Not established")))
        XCTAssertTrue(matched.details.contains(.init(label: "Critical tool states",
            value: "14 receipts preserved exactly once · request 1")))
        XCTAssertFalse(matched.details.contains { $0.value.contains("private-server") })
        other.freeze()
        let failedAfterResponse = try XCTUnwrap(ChatContextStatusPresentation(accounting: nil, runtime: other.snapshot))
        XCTAssertTrue(failedAfterResponse.details.contains(.init(label: "Request evidence", value: "HTTP transport responded")))
    }

    private func decode(_ object: [String: Any]) throws -> NativeRuntimeOutputEnvelope {
        try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self,
            from: JSONSerialization.data(withJSONObject: object))
    }

    private func policy() throws -> NativeRuntimeContextPolicy {
        try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            .init(limit: 32_768, provenance: .manual), purpose: .conversation))
    }
}
