import Foundation
import XCTest
@testable import FusionMac

final class NativeVendorCompatibilityTests: XCTestCase {
    private func program(_ version: String) -> NativeVendorProgram {
        .init(executable: URL(fileURLWithPath: "/private/tmp/unused-\(UUID())"),
              version: version, origin: "Verified fixture")
    }

    func testVerifiedOlderVersionsRequireUpdateWithoutProbing() throws {
        for (vendor, version) in [(NativeVendorExec.Vendor.codex, "0.168.3"), (.claude, "2.1.300")] {
            XCTAssertThrowsError(try NativeVendorCompatibility.admit(program(version), vendor: vendor) {
                XCTFail("An older version must not be probed")
            }) {
                XCTAssertEqual(($0 as? NativeVendorCompatibility.Rejection)?.status.state, .updateRequired)
                XCTAssertEqual(($0 as? NativeVendorCompatibility.Rejection)?.status.installedVersion, version)
            }
        }
    }

    func testTestedVersionsAreSupportedWithoutProbing() throws {
        for (vendor, version) in [(NativeVendorExec.Vendor.codex, "0.169.0"),
                                 (.claude, "2.1.301"), (.claude, "2.1.310"), (.claude, "2.1.318")] {
            let status = try NativeVendorCompatibility.admit(program(version), vendor: vendor) {
                XCTFail("A tested version does not need a schema probe")
            }
            XCTAssertEqual(status, .init(installedVersion: version, state: .supported, reason: nil))
        }
    }

    func testNewerCodexReportsItsVersionEvenWhenSchemaProbeFails() throws {
        var probes = 0
        let version = "0.175.0"
        let status = try NativeVendorCompatibility.admit(program(version), vendor: .codex) { probes += 1 }
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(status, .init(installedVersion: version, state: .newerThanTested, reason: nil))
        let failedProbe = try NativeVendorCompatibility.admit(program(version), vendor: .codex) {
            throw NativeCodexSchemaCompatibility.Failure.unsupported
        }
        XCTAssertEqual(failedProbe, status)
        XCTAssertTrue(NativeCLIDisplayDiagnostics.shared.records.last?.summary.contains("app-server schema check") == true)
    }

    func testCodexQualifiedRangeKeepsProbeAsAWarningAboveBaseline() throws {
        for version in ["0.169.1", "0.173.0", "0.174.0"] {
            var probes = 0
            let status = try NativeVendorCompatibility.admit(program(version), vendor: .codex) { probes += 1 }
            XCTAssertEqual(status.state, .supported)
            XCTAssertEqual(probes, 1)
            let failedProbe = try NativeVendorCompatibility.admit(program(version), vendor: .codex) {
                throw NativeCodexSchemaCompatibility.Failure.unsupported
            }
            XCTAssertEqual(failedProbe, status)
        }
    }

    func testUnknownProbeProcessOwnershipStillBlocksLaunch() {
        XCTAssertThrowsError(try NativeVendorCompatibility.admit(program("0.175.0"), vendor: .codex) {
            throw NativeVendorPrograms.Failure.probeUnsettled
        }) {
            XCTAssertEqual($0 as? NativeVendorPrograms.Failure, .probeUnsettled)
        }
    }

    func testClaudeMinimumAndSideChatCapabilities() throws {
        for version in ["2.1.319", "2.2.0", "3.0.0"] {
            XCTAssertEqual(try NativeVendorCompatibility.admit(program(version), vendor: .claude) {
                XCTFail("Claude does not use the Codex schema probe")
            }.state, .newerThanTested)
        }
        XCTAssertFalse(try NativeClaudeProtocolProfile.verified(version: "2.1.317").supportsSideChat)
        XCTAssertTrue(try NativeClaudeProtocolProfile.verified(version: "2.1.318").supportsSideChat)
        XCTAssertTrue(try NativeClaudeProtocolProfile.verified(version: "2.1.319").supportsSideChat)
        XCTAssertTrue(try NativeClaudeProtocolProfile.verified(version: "2.2.0").supportsSideChat)
    }

    func testCLIDiagnosticsShowsBoundedMethodLabelsAndRedactsPayloads() throws {
        let diagnostics = NativeCLIDisplayDiagnostics()
        diagnostics.recordRefusal(vendor: .codex, check: .approval, kind: .request,
                                  method: "item/permissions/requestApproval")
        XCTAssertEqual(diagnostics.records.last?.summary,
                       "Fusion refused a Codex request (item/permissions/requestApproval) during the approval check.")
        for invalid in ["/private/tmp/example", "line\n", String(repeating: "a", count: 65), "Example: secret"] {
            diagnostics.recordRefusal(vendor: .claude, check: .identity, kind: .event, method: invalid)
            XCTAssertEqual(diagnostics.records.last?.summary,
                           "Fusion refused a Claude Code event (redacted) during the identity check.")
        }
        diagnostics.record(vendor: .claude, ignoredFields: 50_000, ignoredEvents: 3)
        XCTAssertEqual(diagnostics.records.last?.ignoredFields, NativeCLIDisplayDiagnostics.maxCount)
        XCTAssertEqual(diagnostics.records.last?.ignoredEvents, 3)
    }

    func testCodexPackageProfileCannotExecuteAnUnsignedResourcePath() throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-vendor-profile-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try NativeCodexAccountLaunch.packageProfile("(version 1)\n(allow default)",
                                                                  signedPaths: ["verified"])
        func launch(_ name: String) throws -> Int32 {
            let fixture = root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: fixture)
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            child.arguments = ["-D", "INSTALL=" + root.path, "-p", profile, fixture.path]
            child.environment = ["PATH": "/usr/bin:/bin"]
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus
        }
        XCTAssertEqual(try launch("verified"), 0)
        XCTAssertNotEqual(try launch("resource"), 0)
    }
}
