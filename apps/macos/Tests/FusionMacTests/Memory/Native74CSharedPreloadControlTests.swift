import Foundation
import SwiftUI
import XCTest
@testable import FusionMac

final class Native74CSharedPreloadControlTests: XCTestCase {
    func testSetterPersistsExplicitWorkspacePreferenceAndRejectsUnscopedSetting() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-74c-preload-control-" + UUID().uuidString,
                       isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let witness = root.appendingPathComponent("fixture-import-witness", isDirectory: true)
        let vault = try NativeMemoryVault(url: root, importWitnessDirectory: witness)
        try await vault.makeFolder("workspaces/alpha")
        _ = try await vault.save("shared/common.md", text: "shared", expectedHash: nil)
        try await vault.togglePin("shared/common.md")
        try await vault.setSharedPreload(false, workspaceKey: "alpha")
        let configured = try await vault.sharedPreloadEnabled(workspaceKey: "alpha")
        let unscoped = try await vault.sharedPreloadEnabled(workspaceKey: "")
        XCTAssertFalse(configured)
        XCTAssertTrue(unscoped)
        let configurationURL = root.appendingPathComponent(".fusion-native-vault/configuration.json")
        let bytes = try Data(contentsOf: configurationURL)
        do {
            try await vault.setSharedPreload(false, workspaceKey: "")
            XCTFail("An unscoped picker selection changed Shared preload")
        } catch NativeMemoryVault.Failure.invalidPath { }
        XCTAssertEqual(try Data(contentsOf: configurationURL), bytes)
        let reopened = try NativeMemoryVault(url: root, importWitnessDirectory: witness)
        let after = try await reopened.sharedPreloadEnabled(workspaceKey: "alpha")
        XCTAssertFalse(after)
        try await reopened.setSharedPreload(true, workspaceKey: "alpha")
        let context = try await reopened.context(workspaceKey: "alpha", canInspect: false)
        XCTAssertEqual(context.loaded.map(\.path), ["shared/common.md"])
    }

    @MainActor
    func testVaultSharedPreloadControlIsVisibleForAnExplicitWorkspace() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        try await Native74CVisualEvidence.capture(
            NativeMemorySharedPreloadPicker(workspaceKeys: ["alpha"], workspaceKey: .constant("alpha"),
                includeShared: false, isWorking: false, setIncludeShared: { _ in }),
            labels: ["Workspace", "Preload Shared notes"], name: "shared-preload")
    }
}
