import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeContainerWorkspaceStoreTests: XCTestCase {
    func testRestartsWithSameContainerIdentityAndDraftKey() throws {
        let scratch = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("fusion-container-store-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = scratch.appendingPathComponent("registry")
        let draftStore = NativeSSHRemoteDraftStore(directory: scratch.appendingPathComponent("drafts"))
        let workspace = NativeContainerWorkspace(kind: .docker, context: "desktop-linux",
            container: "project", root: "/project", boundEndpoint: "unix:///local/socket",
            boundContainerID: String(repeating: "a", count: 64))
        let store = NativeContainerWorkspaceStore(directory: folder)
        try store.add(workspace, architecture: .arm64)
        let file = "notes/Draft.md"
        let before = try NativeSSHRemoteDraftStore.Key(hostID: workspace.id, root: workspace.root, path: file)
        let draft = try draftStore.save(before, expected: String(repeating: "b", count: 64),
                                        bytes: Data("Owned test draft".utf8), replacing: nil)
        try store.open(file, in: workspace.id)
        let restarted = NativeContainerWorkspaceStore(directory: folder)
        let entry = try XCTUnwrap(restarted.entries.first)
        XCTAssertEqual(entry.workspace, workspace)
        XCTAssertEqual(entry.architecture, "arm64")
        XCTAssertEqual(entry.lastFile, file)
        let reopened = try NativeSSHRemoteDraftStore.Key(hostID: entry.id, root: entry.workspace.root,
                                                         path: XCTUnwrap(entry.lastFile))
        XCTAssertEqual(try draftStore.load(reopened), draft)
        XCTAssertThrowsError(try restarted.open("../unapproved", in: workspace.id))
        XCTAssertEqual(restarted.entries.first?.lastFile, file)
    }

    func testUnboundWorkspaceCannotBePersisted() throws {
        let scratch = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("fusion-container-store-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = NativeContainerWorkspaceStore(directory: scratch)
        let unbound = NativeContainerWorkspace(kind: .docker, context: "desktop-linux", container: "project", root: "/project")
        XCTAssertThrowsError(try store.add(unbound, architecture: .arm64))
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testKubernetesLegacyWorkspaceKeepsBindingAndCanReopenDraftAfterVerification() throws {
        let directory = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("fusion-container-store-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var workspace = NativeContainerWorkspace(kind: .kubernetes, context: "fixture", namespace: "fixtures",
            pod: "fusion-pod", container: "helper", root: "/project",
            boundContainerID: "containerd://" + String(repeating: "a", count: 64), boundPodUID: UUID().uuidString)
        try NativeContainerWorkspaceStore(directory: directory).add(workspace, architecture: nil)
        let store = NativeContainerWorkspaceStore(directory: directory)
        let saved = workspace
        workspace.boundPodUID = UUID().uuidString
        XCTAssertThrowsError(try store.approveArchitecture(.arm64, for: workspace))
        XCTAssertThrowsError(try store.open("draft.md", in: saved.id))
        try store.approveArchitecture(.arm64, for: saved)
        try store.open("draft.md", in: saved.id)
        let entry = try XCTUnwrap(NativeContainerWorkspaceStore(directory: directory).entries.first)
        XCTAssertEqual(entry.workspace, saved)
        XCTAssertEqual(entry.workspace.scopeLabel, "Kubernetes · fixture · fixtures/fusion-pod · helper")
        XCTAssertEqual(entry.architecture, "arm64")
        XCTAssertEqual(entry.lastFile, "draft.md")
    }
}
