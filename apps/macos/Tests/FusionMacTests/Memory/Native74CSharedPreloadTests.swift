import Foundation
import XCTest
@testable import FusionMac

/// Behavior-only RED: persisted optional settings are seeded as JSON so this
/// compiles against the baseline before the Configuration member/setter exists.
final class Native74CSharedPreloadTests: XCTestCase {
    func testSharedOverrideIsWorkspaceLocalAndSurvivesDynamicPinsAndReopen() async throws {
        let fixture = try await fixture()
        try seedOverrides(["alpha": false], at: fixture.root)

        let alpha = try await fixture.vault.context(workspaceKey: "alpha", canInspect: false)
        XCTAssertEqual(alpha.loaded.map(\.path), ["handoffs/common.md", "workspaces/alpha/local.md"])
        XCTAssertFalse(alpha.formatted.contains("SHARED PRELOAD SENTINEL"))
        let beta = try await fixture.vault.context(workspaceKey: "beta", canInspect: false)
        XCTAssertEqual(beta.loaded.map(\.path), ["shared/common.md", "handoffs/common.md", "workspaces/beta/local.md"])
        let unscoped = try await fixture.vault.context(workspaceKey: "", canInspect: false)
        XCTAssertEqual(unscoped.loaded.map(\.path), ["shared/common.md", "handoffs/common.md"])
        XCTAssertEqual(alpha.inventoryCounts.shared, 1, "Disabling preload must not hide the vault inventory")
        let deliberateRead = try await fixture.vault.read("shared/common.md")
        XCTAssertEqual(deliberateRead.text, "SHARED PRELOAD SENTINEL", "Preload preference is not a read-permission revocation")

        _ = try await fixture.vault.save("shared/later.md", text: "LATER SHARED SENTINEL", expectedHash: nil)
        try await fixture.vault.togglePin("shared/later.md")
        try await fixture.vault.setDefault("handoffs")
        let reopened = try NativeMemoryVault(url: fixture.root, importWitnessDirectory: fixture.witness)
        let afterAlpha = try await reopened.context(workspaceKey: "alpha", canInspect: false)
        let afterBeta = try await reopened.context(workspaceKey: "beta", canInspect: false)
        XCTAssertEqual(afterAlpha.loaded.map(\.path), ["handoffs/common.md", "workspaces/alpha/local.md"])
        XCTAssertTrue(afterBeta.loaded.contains { $0.path == "shared/later.md" }, "An override must not freeze the global pin list")
        let config = try await reopened.configuration()
        XCTAssertTrue(config.pins.contains("shared/later.md"))
        XCTAssertEqual(config.defaultFolder, "handoffs")
    }

    func testExplicitIncludeOverridesImportedDefaultWithoutReplacingItsSelectionOrPresentation() async throws {
        let fixture = try await fixture()
        let imported = NativeMemoryVaultPortability.Config(version: 1, includeShared: false,
            selectedPaths: ["shared/common.md", "workspaces/alpha/local.md"],
            defaultWriteFolder: "workspaces/alpha",
            workspacePresentation: .init(label: "Alpha imported label", archived: true))
        let directory = fixture.root.appendingPathComponent(".fusion-native-vault/workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let importedURL = directory.appendingPathComponent("alpha.json")
        let originalBytes = try JSONEncoder().encode(imported)
        try originalBytes.write(to: importedURL)
        try seedOverrides(["alpha": true], at: fixture.root)

        let selected = try await fixture.vault.context(workspaceKey: "alpha", canInspect: false)
        XCTAssertEqual(selected.loaded.map(\.path), ["shared/common.md", "workspaces/alpha/local.md"])
        XCTAssertFalse(selected.loaded.contains { $0.path == "handoffs/common.md" }, "Imported selectedPaths still owns selection")
        let destination = try await fixture.vault.defaultWriteFolder(workspaceKey: "alpha")
        XCTAssertEqual(destination, "workspaces/alpha")
        let savedImported = try await fixture.vault.workspaceConfiguration("alpha")
        XCTAssertEqual(savedImported, imported)

        try await fixture.vault.togglePin("handoffs/common.md")
        let reopened = try NativeMemoryVault(url: fixture.root, importWitnessDirectory: fixture.witness)
        let after = try await reopened.context(workspaceKey: "alpha", canInspect: false)
        XCTAssertEqual(after.loaded.map(\.path), ["shared/common.md", "workspaces/alpha/local.md"])
        XCTAssertEqual(try Data(contentsOf: importedURL), originalBytes,
                       "A local override or pin edit must not rewrite imported presentation/default/selection")
    }

    func testUnsafeWorkspaceOverrideKeysAreRejectedWithoutRewritingConfiguration() async throws {
        for key in ["", "../alpha", "alpha/child", String(repeating: "a", count: 81)] {
            let fixture = try await fixture()
            try seedOverrides([key: false], at: fixture.root)
            let url = fixture.root.appendingPathComponent(".fusion-native-vault/configuration.json")
            let before = try Data(contentsOf: url)
            do {
                _ = try await fixture.vault.configuration()
                XCTFail("Accepted an invalid per-workspace Shared-preload key: \(key)")
            } catch NativeMemoryVault.Failure.invalidPath {
                // Invalid local settings must fail closed through the existing validation surface.
            }
            XCTAssertEqual(try Data(contentsOf: url), before)
        }
    }

    private struct Fixture {
        let root: URL
        let witness: URL
        let vault: NativeMemoryVault
    }

    private func fixture() async throws -> Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-74c-shared-preload-" + UUID().uuidString,
                       isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let witness = root.appendingPathComponent("fixture-import-witness", isDirectory: true)
        let vault = try NativeMemoryVault(url: root, importWitnessDirectory: witness)
        for workspace in ["alpha", "beta"] { try await vault.makeFolder("workspaces/" + workspace) }
        let notes = [
            ("shared/common.md", "SHARED PRELOAD SENTINEL"),
            ("handoffs/common.md", "HANDOFF SENTINEL"),
            ("workspaces/alpha/local.md", "ALPHA SENTINEL"),
            ("workspaces/beta/local.md", "BETA SENTINEL"),
        ]
        for (path, text) in notes {
            _ = try await vault.save(path, text: text, expectedHash: nil)
            try await vault.togglePin(path)
        }
        return .init(root: root, witness: witness, vault: vault)
    }

    private func seedOverrides(_ overrides: [String: Bool], at root: URL) throws {
        let url = root.appendingPathComponent(".fusion-native-vault/configuration.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["sharedPreloadOverrides"] = overrides
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
    }
}
