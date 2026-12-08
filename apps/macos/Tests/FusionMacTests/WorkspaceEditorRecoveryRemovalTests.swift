import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class WorkspaceEditorRecoveryRemovalTests: XCTestCase {
    func testEditorOpensWithoutRecoveryStorageOrReservation() async throws {
        let coordinator = WorkspacePresentationCoordinator(ownerID: LocalProfileID(), storage: NoEditorRecoveryPresentationStorage())
        await coordinator.load()
        let workspace = WorkspaceStore(presentationSession: coordinator.claim(sceneID: nil))
        addTeardownBlock { @MainActor in _ = await workspace.finishNativeClose()?.value }
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.createNewFile()
        let paneID = workspace.layout.focusedPaneID
        XCTAssertNotNil(workspace.projects?.editors.pane(paneID: paneID)?.selectedBuffer,
                        "Editor admission must not wait for recovery inventory, storage, or reservation")
    }

    func testLegacyCopiesAreIgnoredAndLeftByteForByteUnchanged() async throws {
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let sceneID = UUID().uuidString.lowercased()
        let names = ["editor-recovery-\(sceneID)-a.json", "editor-recovery-\(sceneID)-b.json", ".editor-recovery-\(sceneID).tmp", "editor-recovery-malformed"]
        let payload = Data("Synthetic retained editor bytes; intentionally not JSON".utf8)
        for name in names { try payload.write(to: root.appendingPathComponent(name)) }
        let attributes = try names.map { try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent($0).path) }
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let absent = try await storage.load()
        XCTAssertNil(absent, "Legacy editor copies alone must not block presentation storage")
        let document = try WorkspacePresentationDocument(profileID: LocalProfileID(), revision: 1, preferredSceneID: nil, scenes: [])
        let inserted = try await storage.replace(document, expecting: nil)
        XCTAssertTrue(inserted)
        for (index, name) in names.enumerated() {
            let url = root.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: url), payload)
            let after = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(after[.systemFileNumber] as? NSNumber, attributes[index][.systemFileNumber] as? NSNumber)
            XCTAssertEqual(after[.modificationDate] as? Date, attributes[index][.modificationDate] as? Date)
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(Set(entries), Set(names + ["workspace-presentation.json", ".workspace-presentation.lock"]))
    }

    func testRootDoesNotOfferRemovedRecoveryBannerOrReview() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/FusionMac/Views/WorkspaceRootView.swift")
        let source = try String(contentsOf: root, encoding: .utf8)
        for removed in ["editorRecoveryNoticeBanner", "Retry Editor Recovery", "Review Retained Workspace", "Discard Reviewed Recovery"] {
            XCTAssertFalse(source.contains(removed), "Removed recovery UI remains: \(removed)")
        }
    }
}

private actor NoEditorRecoveryPresentationStorage: WorkspacePresentationStoring {
    var document: WorkspacePresentationDocument?
    func load() -> WorkspacePresentationDocument? { document }
    func replace(_ document: WorkspacePresentationDocument, expecting prior: WorkspacePresentationDocument?) -> Bool {
        guard self.document == prior else { return false }
        self.document = document
        return true
    }
}
