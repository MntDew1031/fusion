import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class LocalWorkerPaneRoutingTests: XCTestCase {
    func testLocalWorkerHasDistinctPaneAndNavigationPresentation() {
        XCTAssertEqual(PaneKind.localWorker.rawValue, "localWorker")
        XCTAssertEqual(PaneKind.localWorker.title, "Local Tasks")
        XCTAssertEqual(PaneKind.localWorker.symbol, "cpu")
        XCTAssertEqual(NavigationDestination(kind: .localWorker), .code)
        XCTAssertFalse(NavigationDestination.allCases.contains { $0.rawValue == "localWorker" })
    }

    func testWorkPanelMenuOnlyOffersOrdinaryWorkTabs() {
        XCTAssertEqual(WorkspaceWorkPanelTabBar.addableKinds, [.code, .terminal, .chat, .browser])
        XCTAssertEqual(WorkspaceWorkPanelTabBar.addMenuTitle(for: .localWorker), "Local Tasks")
    }

    func testSelectingLocalWorkerCreatesAndSelectsDedicatedWorkTab() throws {
        let workspace = WorkspaceStore()
        workspace.add(.localWorker)

        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .localWorker })
        XCTAssertEqual(workspace.destination, .code)
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, pane.id)
        XCTAssertEqual(workspace.label(for: pane), "Local Tasks")
    }

    func testChatDraftLaunchCreatesFreshWorkerPaneAndConsumesExactCopyOnce() throws {
        let workspace = WorkspaceStore()
        let chatPane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat })
        let chat = try XCTUnwrap(workspace.chatStore(for: chatPane.id))
        chat.draft = "Inspect the project and make the focused change."

        workspace.beginLocalWorkerTask(from: chatPane.id, brief: chat.draft)

        let taskPane = try XCTUnwrap(workspace.layout.panes.last { $0.kind == .localWorker })
        XCTAssertEqual(workspace.layout.focusedPaneID, taskPane.id)
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, taskPane.id)
        XCTAssertEqual(chat.draft, "Inspect the project and make the focused change.")
        let launch = try XCTUnwrap(workspace.consumeLocalWorkerDraftLaunch(for: taskPane.id))
        XCTAssertEqual(launch.targetPaneID, taskPane.id)
        XCTAssertEqual(launch.brief, chat.draft)
        XCTAssertNil(workspace.consumeLocalWorkerDraftLaunch(for: taskPane.id))
    }

    func testChatDraftLaunchRejectsHiddenOrBlankSourceWithoutAddingPane() throws {
        let workspace = WorkspaceStore()
        let chatPane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat })
        let originalPaneIDs = workspace.layout.panes.map(\.id)

        workspace.beginLocalWorkerTask(from: chatPane.id, brief: "   \n")

        XCTAssertEqual(workspace.layout.panes.map(\.id), originalPaneIDs)
        XCTAssertNil(workspace.pendingLocalWorkerDraftLaunch)
    }

    func testLocalWorkerLayoutRoundTripAndLegacyLayoutDecoding() throws {
        let workspace = WorkspaceStore()
        workspace.add(.localWorker)
        let bytes = try JSONEncoder().encode(workspace.layout)
        let restored = try JSONDecoder().decode(WorkspaceLayout.self, from: bytes)
        XCTAssertEqual(restored, workspace.layout)
        XCTAssertEqual(restored.panes.last?.kind, .localWorker)

        let legacy = #"{"focusedPaneID":"11111111-1111-1111-1111-111111111111","panes":[{"id":"11111111-1111-1111-1111-111111111111","kind":"chat"}],"schemaVersion":1}"#.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(WorkspaceLayout.self, from: legacy)
        XCTAssertEqual(decodedLegacy.panes.map(\.kind), [.chat])
    }

}
