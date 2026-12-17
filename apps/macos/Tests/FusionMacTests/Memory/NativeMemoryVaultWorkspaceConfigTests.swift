import Foundation
import XCTest
@testable import FusionMac

final class NativeMemoryVaultWorkspaceConfigTests: XCTestCase {
    func testMixedWebPreferencesRoundTripAndApplyOnlyInMappedWorkspace() async throws {
        let root = FusionTestHomeVolume.baseDirectory
            .appendingPathComponent("fusion-vault-workspace-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/memory-vault-320-mixed.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        var rows = try XCTUnwrap(object["workspaceConfigs"] as? [[String: Any]])
        var config = try XCTUnwrap(rows[0]["config"] as? [String: Any])
        config["serverSelection"] = "all"
        rows[0]["config"] = config
        object["workspaceConfigs"] = rows
        let archive = try NativeMemoryVaultPortability.decode(JSONSerialization.data(withJSONObject: object))
        let vault = try NativeMemoryVault(url: root)
        let mapping = NativeMemoryVaultPortability.WorkspaceMapping(sourceWorkspaceKey: "source", targetWorkspaceKey: "mapped")
        let preview = try await vault.previewArchive(archive, mappings: [mapping], includeHistory: true)
        XCTAssertEqual(preview.documents.count, 5)
        XCTAssertEqual(preview.workspaceConfigsToCreate.map(\.workspaceKey), ["mapped"])
        try await vault.applyImport(preview)
        let context = try await vault.context(workspaceKey: "mapped", canInspect: false)
        XCTAssertEqual(context.loaded.map(\.path), ["workspaces/mapped/Folder/Data.json", "workspaces/mapped/Folder/Text.txt"])
        let destination = try await vault.defaultWriteFolder(workspaceKey: "mapped")
        XCTAssertEqual(destination, "workspaces/mapped/Folder")
        let unscoped = try await vault.context(workspaceKey: "", canInspect: false)
        XCTAssertTrue(unscoped.loaded.isEmpty)
        let encoded = try await vault.exportArchive(includeHistory: false)
        let roundTrip = try NativeMemoryVaultPortability.decode(encoded)
        let expected = try NativeMemoryVaultPortability.map(archive, mappings: [mapping])
        XCTAssertEqual(roundTrip.workspaceConfigs, expected.workspaceConfigs)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("serverSelection"))
    }
}
