import AppKit
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class WorkbenchPopOutRestoreTests: XCTestCase {
    private func restoredWorkspace() async throws -> WorkspaceStore {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/workbench-369-three-popouts.json")
        let document = try WorkspacePresentationDocument.decode(Data(contentsOf: file))
        let coordinator = WorkspacePresentationCoordinator(ownerID: document.profileID,
            storage: WorkspacePresentationMemoryStorage(document))
        await coordinator.load()
        let workspace = WorkspaceStore(presentationSession: coordinator.claim(sceneID: nil))
        XCTAssertEqual(workspace.layout.panes.map(\.kind), [.chat, .code, .terminal])
        XCTAssertEqual(workspace.layout.poppedPanes.count, 3)
        return workspace
    }

    func testSavedThreePopOutsWaitForParentThenAttachEachOriginalHost() async throws {
        let workspace = try await restoredWorkspace()
        let size = NSRect(x: 0, y: 0, width: 1100, height: 700)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        container.frame = size
        let savedFrames = workspace.layout.poppedPanes
        let ids = Set(savedFrames.keys)
        let hosts = try Dictionary(uniqueKeysWithValues: ids.map { ($0, try XCTUnwrap(container.paneHost(for: $0))) })

        // This pre-window sizing pass hit the assertion in the build 369 crash reports.
        XCTAssertNil(container.window)
        XCTAssertFalse(container.safeAreaRect.isEmpty)
        container.layout()
        XCTAssertTrue(container.visiblePaneIDs.isEmpty)
        XCTAssertTrue(hosts.values.allSatisfy { $0.window == nil && $0.isHidden })

        let parent = NSWindow(contentRect: size, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.contentView = container
        defer {
            _ = workspace.finishNativeClose()
            container.configure(workspace: workspace)
            parent.close()
        }
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.visiblePaneIDs, ids)
        var windows = Set<ObjectIdentifier>()
        for (id, host) in hosts {
            let panel = try XCTUnwrap(container.paneWindow(for: id) as? NativeWorkbenchPaneWindow)
            XCTAssertTrue(panel.owningWorkspaceWindow === parent)
            XCTAssertTrue(panel.contentView === host)
            XCTAssertTrue(host.window === panel)
            XCTAssertFalse(host.isHidden)
            let saved = try XCTUnwrap(savedFrames[id])
            let requested = NSRect(x: saved.x, y: saved.y, width: saved.width, height: saved.height)
            let screens = NSScreen.screens.map(\.visibleFrame)
            XCTAssertTrue(screens.contains { $0.contains(panel.frame) })
            if screens.contains(where: { $0.contains(requested) }) { XCTAssertEqual(panel.frame, requested) }
            windows.insert(ObjectIdentifier(panel))
        }
        XCTAssertEqual(windows.count, 3)
    }

    func testKeptDraftRoundTripsExactBytesAndOpensAsUnsavedCopy() throws {
        let pane = PaneInstance(kind: .code)
        let chat = PaneInstance(kind: .chat)
        let bytes = Data("\u{FEFF}fixture\r\n".utf8)
        let draft = try WorkspaceRetainedEditorDraft(id: UUID(), paneID: pane.id,
            name: "Draft.txt", bytes: bytes, format: .utf8)
        let scene = try WorkspaceScenePresentation(sceneID: UUID(), revision: 1,
            layout: WorkspaceLayout(panes: [chat, pane], focusedPaneID: pane.id),
            chatSelections: [.init(paneID: chat.id, threadID: nil)], retainedEditorDrafts: [draft])
        let document = try WorkspacePresentationDocument(profileID: LocalProfileID(UUID()),
            revision: 1, preferredSceneID: scene.sceneID, scenes: [scene])
        let reopened = try XCTUnwrap(WorkspacePresentationDocument.decode(document.encoded())
            .scenes.first?.retainedEditorDrafts.first).makeDocument()
        XCTAssertEqual(reopened.id, draft.id)
        XCTAssertTrue(reopened.isModified)
        XCTAssertNil(reopened.source)
        XCTAssertEqual(reopened.bytesForExportedCopy(), bytes)
    }

    func testUnplaceablePopOutsReturnToDockedPresentationKeepingEditorsAndChat() async throws {
        let workspace = try await restoredWorkspace()
        let original = workspace.layout
        let gates = RecoveryTestGates()
        let projects = ProjectWindowStore(access: RecoveryAccessStub(gates: gates),
            reader: RecoveryReaderStub(label: "fixture", gates: gates), budget: ProjectResourceBudget())
        workspace.projects = projects
        let code = try XCTUnwrap(original.panes.first { $0.kind == .code })
        let editor = try projects.editors.ensurePane(paneID: code.id)
        let draft = try editor.createUntitledDraft()
        try draft.session.replaceText("Unsaved geometry fallback fixture")
        let chatID = try XCTUnwrap(original.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: chatID))
        chat.draft = "Keep this composer"
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace,
            visibleScreenFrames: { [NSRect(x: 0, y: 0, width: 200, height: 200)] })
        let hosts = try Dictionary(uniqueKeysWithValues: original.panes.map {
            ($0.id, try XCTUnwrap(container.paneHost(for: $0.id)))
        })
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.contentView = container
        defer {
            _ = workspace.finishNativeClose()
            container.configure(workspace: workspace)
            parent.close()
        }
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.layout, try WorkspaceLayout(panes: original.panes, focusedPaneID: original.focusedPaneID))
        XCTAssertNotNil(workspace.errorMessage)
        XCTAssertEqual(container.visiblePaneIDs, [workspace.layout.workPanel.primaryPaneID, original.focusedPaneID])
        for (id, host) in hosts {
            XCTAssertNil(container.paneWindow(for: id))
            XCTAssertTrue(container.paneHost(for: id) === host)
            XCTAssertTrue(host.window === parent)
        }
        XCTAssertTrue(workspace.chatStore(for: chatID) === chat)
        XCTAssertEqual(chat.draft, "Keep this composer")
        XCTAssertTrue(projects.editors.pane(paneID: code.id)?.selectedBuffer === draft)
        XCTAssertEqual(draft.document.text, "Unsaved geometry fallback fixture")
        XCTAssertTrue(draft.session.undo())
        XCTAssertEqual(workspace.terminals.occupiedCount, 0)
    }
}
