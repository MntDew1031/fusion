import XCTest
@testable import FusionMac

@MainActor final class Native74LCommandDeckCoverageTests: XCTestCase {
    func testRemainingEligibleEditorAndProjectActionsAreDiscoverable() throws {
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        let actions = WorkspaceCommands.commandDeckActions(for: workspace,
            openSettings: { _ in }, openNewWindow: {})
        for title in ["Format Active Document", "Show Problems", "Search Workspace Symbols",
                      "Open Browser Preview"] {
            let action = try XCTUnwrap(actions.first { $0.title == title }, title)
            XCTAssertEqual(actions.filter { $0.title == title }.count, 1)
            if title != "Open Browser Preview" {
                XCTAssertFalse(action.isEnabled, "A fresh workspace has no admitted project or document")
            }
        }
        let browser = try XCTUnwrap(actions.first { $0.title == "Open Browser Preview" })
        if browser.isEnabled {
            browser.run()
            XCTAssertEqual(workspace.destination, .browser)
        }
    }
}
