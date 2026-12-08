import XCTest
@testable import FusionMac

@MainActor
final class Native74CCommandDeckParityTests: XCTestCase {
    func testExistingWorkspaceUtilitiesAppearInDeckWithTheirAdmissions() throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        let actions = deck(for: workspace)
        for title in ["New Folder…", "Search Workspace Contents", "Show Git Changes", "Export Current Chat…"] {
            XCTAssertEqual(actions.filter { $0.title == title }.count, 1, "Missing deck action: \(title)")
        }
        XCTAssertFalse(try XCTUnwrap(actions.first { $0.title == "New Folder…" }).isEnabled)
        XCTAssertFalse(try XCTUnwrap(actions.first { $0.title == "Search Workspace Contents" }).isEnabled)
        XCTAssertFalse(try XCTUnwrap(actions.first { $0.title == "Export Current Chat…" }).isEnabled)
    }

    func testDeckCanEnterAndLeaveFocusFieldWithoutChangingPaneLayout() throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        let paneIDs = workspace.layout.panes.map(\.id)
        let focus = workspace.layout.focusedPaneID
        let enter = try XCTUnwrap(deck(for: workspace).first { $0.title == "Enter Focus Field" })
        XCTAssertTrue(enter.isEnabled)
        enter.run()
        let leave = try XCTUnwrap(deck(for: workspace).first { $0.title == "Leave Focus Field" })
        XCTAssertEqual(workspace.layout.panes.map(\.id), paneIDs)
        XCTAssertEqual(workspace.layout.focusedPaneID, focus)
        leave.run()
        XCTAssertTrue(deck(for: workspace).contains { $0.title == "Enter Focus Field" })
    }

    func testCommandDeckAndFocusFieldActionsAreVisible() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.toggleFocusField()
        let titles = ["New Folder…", "Search Workspace Contents", "Show Git Changes",
                      "Export Current Chat…", "Leave Focus Field"]
        let actions = deck(for: workspace).filter { titles.contains($0.title) }
        let view = WorkspaceCommandDeckView(actions: actions, select: { _ in }, cancel: {})
        try await Native74CVisualEvidence.capture(view, labels: titles, name: "command-deck-focus-field",
                                                  size: .init(width: 504, height: 454))
    }

    private func deck(for workspace: WorkspaceStore) -> [WorkspaceDeckAction] {
        WorkspaceCommands.commandDeckActions(for: workspace, openSettings: { _ in }, openNewWindow: {})
    }
}
