import Foundation
import XCTest
@testable import FusionMac

final class NativeRuntimeContextAccountingTests: XCTestCase {
    func testUnnegotiatedLedgerRejectsTelemetryWithoutInventingUsage() throws {
        let ledger = NativeRuntimeContextAccounting(requestID: "subscription", policy: nil)
        XCTAssertThrowsError(try ledger.record(progress: progress()))
        XCTAssertThrowsError(try ledger.record(settlement: .init(charges: [], cleanupConfirmed: true)))
        ledger.freeze()
        XCTAssertEqual(ledger.snapshot.finalReceipt, .notRequested)
        XCTAssertTrue(ledger.snapshot.charges.isEmpty)
        XCTAssertFalse(ledger.snapshot.hasConfirmedSettlement)
    }

    func testProgressRetainsPinnedReservationsBeforeSettlement() throws {
        let policy = try policy()
        let ledger = NativeRuntimeContextAccounting(requestID: "original", policy: policy)
        XCTAssertEqual(ledger.snapshot.finalReceipt, .pending)
        try ledger.record(progress: progress(cycles: 2))
        let first = ledger.snapshot
        XCTAssertEqual(first.requestID, "original")
        XCTAssertEqual(first.policy, policy)
        XCTAssertEqual(first.charges, [try charge()])
        XCTAssertNil(first.charges[0].reported)
        // Several fragments may summarize the same original coverage.
        try ledger.record(progress: progress(cycles: 2, requests: 2))
        try ledger.record(progress: progress(phase: .ready, cycles: 2, requests: 2))
        try ledger.record(progress: progress(cycles: 3, requests: 3))
        XCTAssertEqual(ledger.snapshot.charges.count, 3)
        XCTAssertEqual(first.charges.count, 1, "Snapshots must remain immutable after subsequent records")
    }

    func testProgressRejectsBadOrderAtomically() throws {
        let ledger = try ledger()
        XCTAssertThrowsError(try ledger.record(progress: progress(phase: .ready)))
        XCTAssertThrowsError(try ledger.record(progress: progress(requests: 2)))
        XCTAssertNil(ledger.snapshot.progress)
        try ledger.record(progress: progress(cycles: 3))
        let before = ledger.snapshot
        for next in [try progress(cycles: 2, requests: 2), try progress(cycles: 3),
                     try progress(cycles: 3, requests: 3), try progress(phase: .ready, cycles: 2),
                     try progress(phase: .ready, cycles: 3, requests: 2)] {
            XCTAssertThrowsError(try ledger.record(progress: next))
            XCTAssertEqual(ledger.snapshot, before)
        }
        try ledger.record(progress: progress(phase: .ready, cycles: 3))
        XCTAssertThrowsError(try ledger.record(progress: progress(phase: .ready, cycles: 3)))
    }

    func testSixteenReservedSummaryRequestsAreTheMaximum() throws {
        let ledger = try ledger()
        for count in 1...16 { try ledger.record(progress: progress(requests: count)) }
        let before = ledger.snapshot
        XCTAssertThrowsError(try ledger.record(progress: progress(requests: 17)))
        XCTAssertEqual(ledger.snapshot, before)
        try ledger.record(settlement: .init(charges: Array(repeating: charge(), count: 16), cleanupConfirmed: true))
        XCTAssertTrue(ledger.snapshot.hasConfirmedSettlement)
    }

    func testSettlementRejectsWrongPolicyReservationsAndInsufficientCharges() throws {
        let ledger = try ledger()
        try ledger.record(progress: progress())
        let before = ledger.snapshot
        for charges in [[], [try charge(input: 16_384)], [try charge(output: 512)]] {
            XCTAssertThrowsError(try ledger.record(settlement: .init(charges: charges, cleanupConfirmed: true)))
            XCTAssertEqual(ledger.snapshot, before)
        }
        try ledger.record(settlement: .init(charges: [charge()], cleanupConfirmed: true))
        XCTAssertTrue(ledger.snapshot.hasConfirmedSettlement)
    }

    func testSummaryOutputUsesPinnedPrimaryReserveAndIntegerCapacityDivision() throws {
        for (capacity, primary, expected) in [(1_001, 64, 64), (1_001, 512, 125), (32_768, 8_192, 1_024)] {
            let ledger = NativeRuntimeContextAccounting(requestID: "pinned",
                policy: try policy(capacity: capacity, output: primary))
            try ledger.record(progress: progress())
            XCTAssertEqual(ledger.snapshot.charges[0].reservedInputTokens, capacity)
            XCTAssertEqual(ledger.snapshot.charges[0].reservedOutputTokens, expected)
            try ledger.record(settlement: .init(charges: [charge(input: capacity, output: expected)], cleanupConfirmed: true))
        }
    }

    func testConfirmedSettlementPreservesAbsentFieldsAndRejectsAllFurtherTelemetry() throws {
        let ledger = try ledger()
        try ledger.record(progress: progress())
        let reports = [try charge(usage: .init(inputTokens: 0)), try charge(usage: .init(outputTokens: 20))]
        try ledger.record(settlement: .init(charges: reports, cleanupConfirmed: true))
        let settled = ledger.snapshot
        XCTAssertEqual(settled.charges, reports)
        XCTAssertTrue(settled.hasConfirmedSettlement)
        XCTAssertNil(settled.charges[0].reported?.outputTokens)
        XCTAssertNil(settled.charges[0].reported?.totalTokens)
        XCTAssertNil(settled.charges[1].reported?.inputTokens)
        XCTAssertThrowsError(try ledger.record(settlement: .init(charges: [], cleanupConfirmed: true)))
        XCTAssertThrowsError(try ledger.record(progress: progress(requests: 2)))
        XCTAssertEqual(ledger.snapshot, settled)
        ledger.freeze()
        XCTAssertEqual(ledger.snapshot.finalReceipt, .confirmed)
        XCTAssertEqual(ledger.snapshot.charges, reports)
    }

    func testFalseCleanupReceiptRetainsKnownUsageButCannotConfirmSuccess() throws {
        let ledger = try ledger()
        let reports = [try charge(usage: .init(inputTokens: 15, outputTokens: 0))]
        try ledger.record(settlement: .init(charges: reports, cleanupConfirmed: false))
        XCTAssertEqual(ledger.snapshot.finalReceipt, .cleanupUnconfirmed)
        XCTAssertFalse(ledger.snapshot.hasConfirmedSettlement)
        ledger.freeze()
        XCTAssertEqual(ledger.snapshot.finalReceipt, .cleanupUnconfirmed)
        XCTAssertEqual(ledger.snapshot.charges, reports)
        XCTAssertThrowsError(try ledger.record(settlement: .init(charges: reports, cleanupConfirmed: true)))
    }

    func testMissingReceiptFreezesKnownReservationsAndRejectsLateReport() throws {
        let ledger = try ledger()
        try ledger.record(progress: progress())
        ledger.freeze()
        let frozen = ledger.snapshot
        XCTAssertTrue(frozen.isFrozen)
        XCTAssertEqual(frozen.finalReceipt, .unknown)
        XCTAssertEqual(frozen.charges, [try charge()])
        XCTAssertFalse(frozen.hasConfirmedSettlement)
        XCTAssertThrowsError(try ledger.record(settlement: .init(charges: [charge(usage: .init(totalTokens: 0))], cleanupConfirmed: true)))
        XCTAssertThrowsError(try ledger.record(progress: progress(phase: .ready)))
        ledger.freeze()
        XCTAssertEqual(ledger.snapshot, frozen)
    }

    func testMissingReceiptWithoutProgressIsUnknownRatherThanZeroConsumption() throws {
        let missing = try ledger()
        missing.freeze()
        XCTAssertEqual(missing.snapshot.finalReceipt, .unknown)
        XCTAssertTrue(missing.snapshot.charges.isEmpty)
        let knownEmpty = try ledger()
        try knownEmpty.record(settlement: .init(charges: [], cleanupConfirmed: true))
        knownEmpty.freeze()
        XCTAssertEqual(knownEmpty.snapshot.finalReceipt, .confirmed)
        XCTAssertTrue(knownEmpty.snapshot.charges.isEmpty)
    }

    func testConcurrentSettlementAndRetirementHaveOneImmutableOutcome() throws {
        let ledger = try ledger()
        try ledger.record(progress: progress())
        let receipt = try NativeRuntimeContextSettlement(charges: [charge(usage: .init(inputTokens: 0))], cleanupConfirmed: true)
        DispatchQueue.concurrentPerform(iterations: 32) { iteration in
            if iteration.isMultiple(of: 2) { ledger.freeze() }
            else { try? ledger.record(settlement: receipt) }
            _ = ledger.snapshot
        }
        let frozen = ledger.snapshot
        XCTAssertTrue(frozen.isFrozen)
        XCTAssertTrue([NativeRuntimeContextFinalReceipt.unknown, .confirmed].contains(frozen.finalReceipt))
        XCTAssertEqual(frozen.charges.count, 1)
        XCTAssertEqual(frozen.charges[0].reported?.inputTokens, frozen.hasConfirmedSettlement ? 0 : nil)
        XCTAssertThrowsError(try ledger.record(settlement: receipt))
        XCTAssertEqual(ledger.snapshot, frozen)
    }

    private func policy(capacity: Int = 32_768, output: Int = 8_192) throws -> NativeRuntimeContextPolicy {
        let object: [String: Any] = ["version": 1, "capacityTokens": capacity, "capacityProvenance": "manual",
                                    "outputReserveTokens": output, "accountingPolicy": NativeRuntimeProtocolV3.contextAccountingPolicy]
        return try JSONDecoder().decode(NativeRuntimeContextPolicy.self, from: JSONSerialization.data(withJSONObject: object))
    }
    private func ledger() throws -> NativeRuntimeContextAccounting {
        NativeRuntimeContextAccounting(requestID: "original", policy: try policy())
    }
    private func progress(phase: NativeRuntimeContextProgress.Phase = .summarizing,
                          cycles: Int = 1, requests: Int = 1) throws -> NativeRuntimeContextProgress {
        try .init(phase: phase, coveredCycles: cycles, summaryRequests: requests)
    }
    private func charge(input: Int = 32_768, output: Int = 1_024,
                        usage: NativeRuntimeTokenUsage? = nil) throws -> NativeRuntimeContextCharge {
        try .init(reservedInputTokens: input, reservedOutputTokens: output, reported: usage)
    }
}
