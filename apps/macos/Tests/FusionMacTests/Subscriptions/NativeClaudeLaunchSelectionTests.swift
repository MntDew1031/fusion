import Foundation
import XCTest
@testable import FusionMac

/// Claude profile behavior after selection by the shared signed-program resolver.
final class NativeClaudeLaunchSelectionTests: XCTestCase {
    func testNewSessionProgramReusesPrivateStateLeaseAndKeepsOldLaunchImmutable() throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionClaudeRefresh-" + UUID().uuidString)
        let launch = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: root)
        defer {
            _ = launch.lease.releaseAfterOwnedDrain()
            try? FileManager.default.removeItem(at: root)
        }
        let executable = root.appendingPathComponent("new-claude")
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let program = NativeVendorProgram(executable: executable, version: "2.1.319", origin: "fixture")
        let updated = try launch.replacingVerifiedProgram(program)
        XCTAssertTrue(updated.lease === launch.lease)
        XCTAssertEqual(updated.directory, launch.directory)
        XCTAssertEqual(updated.environment, launch.environment)
        XCTAssertEqual(updated.prefixArguments.last, executable.path)
        XCTAssertEqual(updated.protocolProfile.rawValue, "2.1.319")
        XCTAssertEqual(launch.protocolProfile.rawValue, "2.1.301")
        try Data("changed".utf8).write(to: executable)
        XCTAssertThrowsError(try updated.requireCurrent())
    }

    func testWorkspaceCanConstructFor318AndLaterProfiles() throws {
        let configuration = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: NativeSubscriptionToolCatalog.readNames)
        for profile in [NativeClaudeProtocolProfile.candidate2_1_301, .candidate2_1_318,
                        try NativeClaudeProtocolProfile.verified(version: "2.1.319")] {
            let make = { try NativeClaudeWorkspaceSession(runID: UUID(), initializeID: .init("init"), selectedModel: "opus",
                catalog: .init(configuration: configuration), protocolProfile: profile) }
            XCTAssertNoThrow(try make())
        }
    }

    func testRateLimitOffersAreAcceptedOnlyFor318AndOnlyInTheirSchema() {
        let usage: [String: Any] = ["kind": "pct_off", "headlinePct": 20, "daysLeft": 3, "label": "offer"]
        let admin: [String: Any] = ["state": "can_ask", "label": "Ask", "doneLabel": "Asked", "confirm": true,
                                    "confirmPrompt": "Send?", "revision": 2]
        let window: [String: Any] = ["utilization": 0.4, "resetsAt": 1_800_000_000, "status": "allowed", "surpassedThreshold": 0.5]
        let accepted: [[String: Any]] = [
            ["status": "allowed", "usageCreditOffer": usage],
            ["status": "allowed", "adminRequestOffer": admin],
            ["status": "allowed", "unifiedWindows": ["five_hour": window]]
        ]
        for info in accepted {
            XCTAssertTrue(NativeClaudeRateLimitInfoValidator.accepts(info, profile: .candidate2_1_318), "\(info)")
            XCTAssertFalse(NativeClaudeRateLimitInfoValidator.accepts(info, profile: .candidate2_1_301), "\(info)")
        }
        var badUsage = usage; badUsage["kind"] = "free"
        var extraUsage = usage; extraUsage["url"] = "https://example.invalid"
        var badAdmin = admin; badAdmin["confirm"] = "yes"
        var badWindow = window; badWindow["status"] = "maybe"
        var shortWindow = window; shortWindow.removeValue(forKey: "resetsAt")
        let refused: [[String: Any]] = [
            ["status": "allowed", "usageCreditOffer": badUsage],
            ["status": "allowed", "usageCreditOffer": extraUsage],
            ["status": "allowed", "adminRequestOffer": badAdmin],
            ["status": "allowed", "unifiedWindows": ["five_hour": badWindow]],
            ["status": "allowed", "unifiedWindows": ["five_hour": shortWindow]]
        ]
        for info in refused {
            XCTAssertFalse(NativeClaudeRateLimitInfoValidator.accepts(info, profile: .candidate2_1_318), "\(info)")
        }
    }
}
