import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexPrivateStateTests: XCTestCase {
    func testVendorSystemSkillsAndExactPinnedArgvHelpersCanReconnectWithoutReadingContents() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try directory("home/.codex/skills/.system/openai-docs", root)
        try file("home/.codex/skills/.system/openai-docs/SKILL.md", root)
        try file("home/.codex/auth.json", root)
        for name in ["applypatch", "apply_patch", "codex-execve-wrapper"] {
            try helper(name, target: NativeCodexAccountLaunch.executable.path, root)
        }
        let auth = root.appendingPathComponent("home/.codex/auth.json")
        // Metadata-only admission must not need credential read permission.
        XCTAssertEqual(chmod(auth.path, 0), 0)
        try NativeCodexAccountLaunch.validatePrivateTree(root)
        try NativeCodexAccountLaunch.validatePrivateTree(root)
        var status = stat(); XCTAssertEqual(lstat(auth.path, &status), 0)
        XCTAssertEqual(status.st_mode & 0o777, 0)
    }

    func testHelperExceptionRejectsOtherTargetsNamesLocationsAndDirectoryLinks() throws {
        for (name, target, location) in [
            ("apply_patch", "/bin/sh", "home/.codex/tmp/arg0/codex-arg0ABC123"),
            ("apply_patch", "../../../../outside", "home/.codex/tmp/arg0/codex-arg0ABC123"),
            ("arbitrary", NativeCodexAccountLaunch.executable.path, "home/.codex/tmp/arg0/codex-arg0ABC123"),
            ("apply_patch", NativeCodexAccountLaunch.executable.path, "home/.codex/tmp/arg0/codex-arg0-too-long"),
            ("apply_patch", NativeCodexAccountLaunch.executable.path, "home/.codex/skills/.system")
        ] {
            let root = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            try directory(location, root)
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(location + "/" + name).path, withDestinationPath: target)
            assertUnsupported(root)
        }
    }

    func testCustomSkillConfigurationAndNonDirectorySystemRootStayRejected() throws {
        for path in ["home/.codex/skills/custom/SKILL.md", "home/.codex/config.toml",
                     "home/.codex/skills/.system/agents.md", "neutral/hooks/action", "home/.codex/skills/.system"] {
            let root = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            try file(path, root)
            assertUnsupported(root)
        }
    }

    func testUnsafePermissionsHardlinksAndFilesystemAliasesRemainRejected() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try file("regular", root)
        let regular = root.appendingPathComponent("regular")
        XCTAssertEqual(chmod(regular.path, 0o666), 0)
        XCTAssertThrowsError(try NativeCodexAccountLaunch.validatePrivateTree(root)) {
            XCTAssertEqual($0 as? NativeCodexAccountLaunchError, .privateStatePermissions)
        }
        XCTAssertEqual(chmod(regular.path, 0o600), 0)
        let hardlink = root.appendingPathComponent("hardlink")
        XCTAssertEqual(link(regular.path, hardlink.path), 0)
        assertUnsupported(root)
        try FileManager.default.removeItem(at: hardlink)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("home").path, withDestinationPath: "/private/tmp")
        assertUnsupported(root)
    }

    @MainActor func testPrivateStateFailuresHaveFixedActionableCopy() {
        for error in [NativeCodexAccountLaunchError.privateStateUnsupported, .privateStatePermissions, .privateStateLimit, .privateStateUnavailable] {
            let message = NativeCodexSubscriptionStore.connectionFailureMessage(error)
            XCTAssertTrue(message.contains("private Codex state"))
            XCTAssertFalse(message.contains("Check your network"))
        }
    }

    private func assertUnsupported(_ root: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try NativeCodexAccountLaunch.validatePrivateTree(root), file: file, line: line) {
            XCTAssertEqual($0 as? NativeCodexAccountLaunchError, .privateStateUnsupported, file: file, line: line)
        }
    }
    private func fixture() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-state-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
    private func directory(_ relative: String, _ root: URL) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(relative), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    private func file(_ relative: String, _ root: URL) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data("synthetic fixture".utf8), attributes: [.posixPermissions: 0o600]))
    }
    private func helper(_ name: String, target: String, _ root: URL) throws {
        let folder = "home/.codex/tmp/arg0/codex-arg0ABC123"
        try directory(folder, root)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(folder + "/" + name).path, withDestinationPath: target)
    }
}
