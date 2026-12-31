import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// A saved presentation for build 533 contains only the person's panes.
final class AgentTabPresentationCompatibilityTests: XCTestCase {
    func testFivePersonPanesRemainReadableWithFourPrivateTabsBesidePresentation() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let owner = LocalProfileID(), sceneID = UUID()
        var layout = WorkspaceLayout()
        for kind in [PaneKind.code, .browser, .terminal, .browser] {
            try layout.add(kind)
        }
        let chatID = try XCTUnwrap(layout.panes.first(where: { $0.kind == .chat })?.id)
        let ownerTab = WorkspaceAgentBrowserOwner(chatPaneID: chatID, threadID: UUID())
        let personIDs = Set(layout.panes.map(\.id))
        let agentIDs = try (0..<4).map { _ in try layout.addAgentBrowser(owner: ownerTab).id }
        try layout.useAsPrimary(agentIDs[0])
        XCTAssertTrue(personIDs.isDisjoint(with: agentIDs))
        XCTAssertEqual(layout.userPaneCount, 5)
        XCTAssertEqual(layout.agentBrowserCount(for: ownerTab), 4)
        let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: 1, layout: layout,
            chatSelections: [.init(paneID: chatID, threadID: ownerTab.threadID)])
        let presentation = try WorkspacePresentationDocument(profileID: owner, revision: 1,
            preferredSceneID: sceneID, scenes: [scene])
        let inserted = try await storage.replace(presentation, expecting: nil)
        XCTAssertTrue(inserted)

        let companion = root.appendingPathComponent("workspace-agent-tabs.json")
        let projectedScene = try WorkspaceScenePresentation(sceneID: sceneID, revision: 1,
            layout: layout.userPaneProjection, chatSelections: scene.chatSelections)
        let projected = try WorkspacePresentationDocument(profileID: owner, revision: 1,
            preferredSceneID: sceneID, scenes: [projectedScene])
        let primaryBytes = try assertM64LegacyPresentationReadable(at: root, expected: projected)
        if let proofPath = ProcessInfo.processInfo.environment["FUSION_M64_PRIMARY_PROOF"], !proofPath.isEmpty {
            let proof = URL(fileURLWithPath: proofPath)
            guard proofPath.hasPrefix("/"), proof.standardizedFileURL.path == proofPath,
                  proof.lastPathComponent == "m64-primary-534-synthetic.json" else {
                XCTFail("FUSION_M64_PRIMARY_PROOF must name the dedicated synthetic JSON file")
                return
            }
            try primaryBytes.write(to: proof, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: proof.path)
        }
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: primaryBytes) as? [String: Any])
        let scenes = try XCTUnwrap(wire["scenes"] as? [[String: Any]])
        let savedLayout = try XCTUnwrap(scenes.first?["layout"] as? [String: Any])
        XCTAssertEqual((savedLayout["panes"] as? [[String: Any]])?.count, 5)

        let reopened = try await storage.loadForStartup(ownerID: owner)
        XCTAssertEqual(reopened.document, presentation)
        XCTAssertFalse(reopened.recovered)
        XCTAssertEqual(reopened.document?.scenes.first?.layout.workPanel.primaryPaneID, agentIDs[0])
        XCTAssertEqual(Set(reopened.document?.scenes.first?.layout.agentBrowserOwners.keys.map { $0 } ?? []), Set(agentIDs))
        let mode = try FileManager.default.attributesOfItem(atPath: companion.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testClosingPrimaryNeverPromotesPrivateBrowserAheadOfRemainingPersonPane() throws {
        let code = PaneInstance(kind: .code), chat = PaneInstance(kind: .chat)
        let panel = try WorkspaceWorkPanel(primaryPaneID: code.id, selectedTabID: chat.id)
        var layout = try WorkspaceLayout(panes: [code, chat], focusedPaneID: code.id, workPanel: panel)
        let owner = WorkspaceAgentBrowserOwner(chatPaneID: chat.id, threadID: UUID())
        let agent = try layout.addAgentBrowser(owner: owner)
        XCTAssertEqual(layout.workPanel.selectedTabID, agent.id)

        try layout.close(id: code.id)

        XCTAssertEqual(layout.workPanel.primaryPaneID, chat.id)
        XCTAssertEqual(layout.userPaneCount, 1)
        XCTAssertEqual(layout.userPaneProjection.panes, [chat])
    }

    func testSixthConversationCanOpenFourPrivateTabsAboveFullPersonPanel() throws {
        var layout = WorkspaceLayout()
        for kind in [PaneKind.code, .browser, .terminal, .browser] { try layout.add(kind) }
        let chatID = try XCTUnwrap(layout.panes.first(where: { $0.kind == .chat })?.id)
        let personalIDs = Set(layout.panes.map(\.id))
        for _ in 0..<6 {
            let owner = WorkspaceAgentBrowserOwner(chatPaneID: chatID, threadID: UUID())
            for _ in 0..<4 { _ = try layout.addAgentBrowser(owner: owner) }
            XCTAssertEqual(layout.agentBrowserCount(for: owner), 4)
            XCTAssertThrowsError(try layout.addAgentBrowser(owner: owner)) { error in
                XCTAssertEqual(error as? WorkspaceLayoutError, .paneLimitReached)
            }
        }
        XCTAssertEqual(layout.userPaneCount, 5)
        XCTAssertEqual(layout.panes.count, 29)
        XCTAssertEqual(Set(layout.panes.prefix(5).map(\.id)), personalIDs)
    }

    func testWrongOwnerRevisionOrPrimaryBytesCannotRestoreAgentTabs() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let profile = LocalProfileID(), sceneID = UUID()
        var layout = WorkspaceLayout()
        let chatID = try XCTUnwrap(layout.panes.first?.id)
        let threadID = UUID()
        _ = try layout.addAgentBrowser(owner: .init(chatPaneID: chatID, threadID: threadID))
        func document(_ layout: WorkspaceLayout) throws -> WorkspacePresentationDocument {
            let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: 1,
                layout: layout, chatSelections: [.init(paneID: chatID, threadID: threadID)])
            return try WorkspacePresentationDocument(profileID: profile, revision: 1,
                preferredSceneID: sceneID, scenes: [scene])
        }
        let original = try document(layout), projected = try document(layout.userPaneProjection)
        let inserted = try await storage.replace(original, expecting: nil)
        XCTAssertTrue(inserted)
        let sidecar = root.appendingPathComponent("workspace-agent-tabs.json")
        let originalBytes = try Data(contentsOf: sidecar)
        let mismatches: [(String, Any)] = [
            ("profileID", LocalProfileID().rawValue.uuidString),
            ("revision", 2),
            ("primarySHA256", Data(repeating: 0, count: 32).base64EncodedString())
        ]
        for (key, replacement) in mismatches {
            var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: originalBytes) as? [String: Any])
            var records = try XCTUnwrap(wire["records"] as? [[String: Any]])
            XCTAssertEqual(records.count, 1)
            records[0][key] = replacement
            wire["records"] = records
            try JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys]).write(to: sidecar)
            let reopened = try await storage.loadForStartup(ownerID: profile)
            XCTAssertEqual(reopened.document, projected, "Mismatched \(key) must not attach private tabs")
            XCTAssertFalse(reopened.recovered)
            try originalBytes.write(to: sidecar)
        }
        let restored = try await storage.loadForStartup(ownerID: profile)
        XCTAssertEqual(restored.document, original)
    }

    func testMalformedCompanionKeepsPrimaryReadableAndIsReplacedOnScopedSave() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let profile = LocalProfileID(), sceneID = UUID(), threadID = UUID()
        var layout = WorkspaceLayout()
        let chatID = try XCTUnwrap(layout.panes.first?.id)
        _ = try layout.addAgentBrowser(owner: .init(chatPaneID: chatID, threadID: threadID))
        func document(_ layout: WorkspaceLayout, revision: UInt64) throws -> WorkspacePresentationDocument {
            let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: revision,
                layout: layout, chatSelections: [.init(paneID: chatID, threadID: threadID)])
            return try WorkspacePresentationDocument(profileID: profile, revision: revision,
                preferredSceneID: sceneID, scenes: [scene])
        }
        let original = try document(layout, revision: 1)
        let inserted = try await storage.replace(original, expecting: nil)
        XCTAssertTrue(inserted)
        let primary = root.appendingPathComponent("workspace-presentation.json")
        let primaryBytes = try Data(contentsOf: primary)
        let sidecar = root.appendingPathComponent("workspace-agent-tabs.json")
        let malformed = Data("{malformed companion".utf8)
        try malformed.write(to: sidecar)

        let reopened = try await storage.loadForStartup(ownerID: profile)
        let projected = try document(layout.userPaneProjection, revision: 1)
        XCTAssertEqual(reopened.document, projected)
        XCTAssertFalse(reopened.recovered)
        let direct = try await storage.load()
        XCTAssertEqual(direct, projected)
        XCTAssertEqual(try Data(contentsOf: primary), primaryBytes)
        XCTAssertEqual(try Data(contentsOf: sidecar), malformed)

        let next = try document(layout, revision: 2)
        let saved = try await storage.replace(next, expecting: projected)
        XCTAssertTrue(saved)
        let after = try await storage.load()
        XCTAssertEqual(after, next)
        XCTAssertNotEqual(try Data(contentsOf: sidecar), malformed)
    }

    func testFailedPrimaryReplacementKeepsPriorAgentTabSidecarReachable() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("presentation")
        let storage = WorkspacePresentationFileStorage(rootURL: root)
        let profile = LocalProfileID(), sceneID = UUID(), threadID = UUID()
        var layout = WorkspaceLayout()
        let chatID = try XCTUnwrap(layout.panes.first?.id)
        let owner = WorkspaceAgentBrowserOwner(chatPaneID: chatID, threadID: threadID)
        let firstTab = try layout.addAgentBrowser(owner: owner)
        _ = try layout.addAgentBrowser(owner: owner)
        func document(_ layout: WorkspaceLayout, revision: UInt64) throws -> WorkspacePresentationDocument {
            let scene = try WorkspaceScenePresentation(sceneID: sceneID, revision: revision,
                layout: layout, chatSelections: [.init(paneID: chatID, threadID: threadID)])
            return try WorkspacePresentationDocument(profileID: profile, revision: revision,
                preferredSceneID: sceneID, scenes: [scene])
        }
        let previous = try document(layout, revision: 1)
        let inserted = try await storage.replace(previous, expecting: nil)
        XCTAssertTrue(inserted)
        try layout.selectWorkTab(firstTab.id)
        let next = try document(layout, revision: 2)
        let checkpoints = M64CheckpointCounter()
        let interrupted = WorkspacePresentationFileStorage(rootURL: root) { point in
            if case .temporarySynced = point, checkpoints.increment() == 2 { throw M64InterruptedSave.interrupted }
        }
        do {
            _ = try await interrupted.replace(next, expecting: previous)
            XCTFail("Primary save should have been interrupted after sidecar publication")
        } catch M64InterruptedSave.interrupted { }

        let reopened = try await storage.loadForStartup(ownerID: profile)
        XCTAssertEqual(reopened.document, previous)
        let sidecar = root.appendingPathComponent("workspace-agent-tabs.json")
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
        XCTAssertEqual((wire["records"] as? [[String: Any]])?.count, 2)
    }

    private enum M64InterruptedSave: Error { case interrupted }

    private final class M64CheckpointCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    }
}

/// Reusable way-back check for an actual saved primary path. The M64 round-trip
/// test can call this after its agent-tab sidecar is published.
@discardableResult
func assertM64LegacyPresentationReadable(at root: URL, expected: WorkspacePresentationDocument) throws -> Data {
    let bytes = try Data(contentsOf: root.appendingPathComponent("workspace-presentation.json"))
    let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    XCTAssertTrue((1...7).contains(try XCTUnwrap(wire["schemaVersion"] as? Int)))
    XCTAssertEqual(Set(wire.keys).subtracting([
        "schemaVersion", "profileID", "revision", "preferredSceneID", "scenes", "projectLayouts"
    ]), [])
    func assertLegacyLayout(_ layout: [String: Any]) throws {
        XCTAssertEqual(layout["schemaVersion"] as? Int, 3)
        XCTAssertLessThanOrEqual(try XCTUnwrap((layout["panes"] as? [[String: Any]])?.count), 5)
        XCTAssertEqual(Set(layout.keys).subtracting([
            "schemaVersion", "panes", "focusedPaneID", "workPanel", "splitPaneID", "poppedPanes"
        ]), [])
    }
    let scenes = try XCTUnwrap(wire["scenes"] as? [[String: Any]])
    for scene in scenes {
        XCTAssertEqual(Set(scene.keys).subtracting([
            "sceneID", "revision", "layout", "chatSelections", "composerDrafts", "retainedEditorDrafts",
            "editorRecoveryReserved", "editorRecoveryReference", "projectSelection"
        ]), [])
        try assertLegacyLayout(XCTUnwrap(scene["layout"] as? [String: Any]))
    }
    if let projectLayouts = wire["projectLayouts"] as? [String: [String: Any]] {
        for layout in projectLayouts.values { try assertLegacyLayout(layout) }
    }
    XCTAssertEqual(try WorkspacePresentationDocument.decode(bytes), expected)
    return bytes
}
