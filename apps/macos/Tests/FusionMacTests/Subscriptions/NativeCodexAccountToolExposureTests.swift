import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexAccountToolExposureTests: XCTestCase {
    func testPinnedLaunchExposesOnlyFusionNamespaceDirectlyWithoutEnablingHost() throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_CODEX_INITIALIZE_ONLY"] == "1" else {
            throw XCTSkip("Set FUSION_TEST_CODEX_INITIALIZE_ONLY=1 for pinned launch policy checks.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-direct-namespace-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        let overrides = launch.arguments.indices.compactMap { index -> String? in
            guard launch.arguments[index] == "-c", index + 1 < launch.arguments.count else { return nil }
            return launch.arguments[index + 1]
        }
        XCTAssertEqual(overrides.filter { $0.hasPrefix("features.code_mode.") },
                       ["features.code_mode.direct_only_tool_namespaces=[\"fusion\"]"])
        XCTAssertEqual(overrides.filter { $0.hasPrefix("features.code_mode_host=") },
                       ["features.code_mode_host=false"])
        XCTAssertEqual(overrides.filter { $0.hasPrefix("agents.enabled=") }, ["agents.enabled=false"])
        XCTAssertFalse(overrides.contains("features.code_mode=true"))
        XCTAssertFalse(overrides.contains("features.code_mode_only=true"))
        for name in ["shell_tool", "unified_exec", "hooks", "plugins", "apps", "browser_use", "multi_agent"] {
            XCTAssertTrue(overrides.contains("features.\(name)=false"), name)
        }
        let profileIndex = try XCTUnwrap(launch.arguments.firstIndex(of: "-p"))
        XCTAssertTrue(launch.arguments[profileIndex + 1].contains("(deny process-fork)"))
    }
}
