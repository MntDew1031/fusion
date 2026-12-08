import Foundation
import XCTest
@testable import FusionMac

final class NativeRuntimeContextTelemetryProtocolTests: XCTestCase {
    func testProgressDecodesExactWireFieldsAndBounds() throws {
        let value = try decode(progress()).contextProgress
        XCTAssertEqual(value, try NativeRuntimeContextProgress(phase: .summarizing, coveredCycles: 1, summaryRequests: 1))
        let ready = try decode(progress(phase: "ready", cycles: 512, requests: 32))
        XCTAssertEqual(ready.contextProgress?.phase, .ready)
        XCTAssertEqual(ready.contextProgress?.coveredCycles, 512)
        XCTAssertNil(ready.contextSettlement)
        XCTAssertNil(ready.text)
    }

    func testProgressRejectsMissingExtraNullAndInvalidFields() throws {
        let original = progress()
        for key in original.keys {
            var candidate = original; candidate.removeValue(forKey: key)
            XCTAssertThrowsError(try decode(candidate), "Missing \(key)")
            candidate = original; candidate[key] = NSNull()
            XCTAssertThrowsError(try decode(candidate), "Null \(key)")
        }
        var extra = original; extra["usage"] = ["inputTokens": 0]
        XCTAssertThrowsError(try decode(extra))
        for phase in ["working", "", "READY"] {
            XCTAssertThrowsError(try decode(progress(phase: phase)))
        }
        for value in [0, -1, 513, 1.5, true, "1"] as [Any] {
            var candidate = original; candidate["coveredCycles"] = value
            XCTAssertThrowsError(try decode(candidate))
        }
        for value in [0, -1, 33, 1.5, true, "1"] as [Any] {
            var candidate = original; candidate["summaryRequests"] = value
            XCTAssertThrowsError(try decode(candidate))
        }
        for value in ["", "has space", String(repeating: "a", count: 65), "å"] {
            var candidate = original; candidate["requestId"] = value
            XCTAssertThrowsError(try decode(candidate))
        }
    }

    func testSettlementRequiresBooleanAndAcceptsFalseWithoutLosingCharges() throws {
        for confirmed in [true, false] {
            let result = try XCTUnwrap(decode(settlement(charges: [charge()], cleanup: confirmed)).contextSettlement)
            XCTAssertEqual(result.cleanupConfirmed, confirmed)
            XCTAssertEqual(result.charges.count, 1)
        }
        var absent = settlement(charges: []); absent.removeValue(forKey: "cleanupConfirmed")
        XCTAssertThrowsError(try decode(absent))
        for invalid in [NSNull(), 0, 1, "true", [true]] as [Any] {
            XCTAssertThrowsError(try decode(settlement(charges: [], cleanup: invalid)))
        }
    }

    func testSettlementRejectsMissingAndExtraFieldsAndOversizedChargeArray() throws {
        let original = settlement(charges: [])
        for key in original.keys {
            var candidate = original; candidate.removeValue(forKey: key)
            XCTAssertThrowsError(try decode(candidate), "Missing \(key)")
        }
        var extra = original; extra["phase"] = "ready"
        XCTAssertThrowsError(try decode(extra))
        XCTAssertEqual(try decode(settlement(charges: Array(repeating: charge(), count: 16)))
            .contextSettlement?.charges.count, 16)
        XCTAssertThrowsError(try decode(settlement(charges: Array(repeating: charge(), count: 17))))
        var nullCharges = original; nullCharges["charges"] = NSNull()
        XCTAssertThrowsError(try decode(nullCharges))
    }

    func testChargeRejectsInvalidReservationsExtraFieldsAndNullReports() throws {
        var candidates: [[String: Any]] = []
        for key in ["reservedInputTokens", "reservedOutputTokens"] {
            var missing = charge(); missing.removeValue(forKey: key); candidates.append(missing)
            for invalid in [NSNull(), -1, 0, 1.5, true, "1024"] as [Any] {
                var candidate = charge(); candidate[key] = invalid; candidates.append(candidate)
            }
        }
        for invalid in [999, 2_000_001] {
            var candidate = charge(); candidate["reservedInputTokens"] = invalid; candidates.append(candidate)
        }
        for invalid in [63, 1_025] {
            var candidate = charge(); candidate["reservedOutputTokens"] = invalid; candidates.append(candidate)
        }
        var extra = charge(); extra["requestId"] = "foreign"; candidates.append(extra)
        for invalid in [NSNull(), [:], ["inputTokens": NSNull()], ["inputTokens": -1],
                             ["outputTokens": 1.5], ["totalTokens": 1_000_000_001], ["other": 0]] as [Any] {
            var candidate = charge(); candidate["reported"] = invalid; candidates.append(candidate)
        }
        for candidate in candidates {
            XCTAssertThrowsError(try decode(settlement(charges: [candidate])))
        }
    }

    func testReportsPreserveAbsentVersusZeroAndDoNotDeriveTotals() throws {
        var zero = charge(); zero["reported"] = ["inputTokens": 0]
        var partial = charge(); partial["reported"] = ["inputTokens": 10, "outputTokens": 20]
        let result = try XCTUnwrap(decode(settlement(charges: [charge(), zero, partial])).contextSettlement)
        XCTAssertNil(result.charges[0].reported)
        XCTAssertEqual(result.charges[1].reported?.inputTokens, 0)
        XCTAssertNil(result.charges[1].reported?.outputTokens)
        XCTAssertNil(result.charges[1].reported?.totalTokens)
        XCTAssertNil(result.charges[2].reported?.totalTokens)
        XCTAssertEqual(try decode(settlement(charges: [])).contextSettlement?.charges, [])
    }

    private func decode(_ object: [String: Any]) throws -> NativeRuntimeOutputEnvelope {
        try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self,
                                from: JSONSerialization.data(withJSONObject: object))
    }
    private func progress(phase: String = "summarizing", cycles: Int = 1, requests: Int = 1) -> [String: Any] {
        ["type": "context-progress", "requestId": "owned_1", "phase": phase,
         "coveredCycles": cycles, "summaryRequests": requests]
    }
    private func charge() -> [String: Any] {
        ["reservedInputTokens": 32_768, "reservedOutputTokens": 1_024]
    }
    private func settlement(charges: [[String: Any]], cleanup: Any = true) -> [String: Any] {
        ["type": "context-settled", "requestId": "owned_1", "charges": charges, "cleanupConfirmed": cleanup]
    }
}
