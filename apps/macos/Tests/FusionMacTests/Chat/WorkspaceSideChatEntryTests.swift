import Foundation
import XCTest
@testable import FusionMac

final class WorkspaceSideChatEntryTests: XCTestCase {
    func testNewTabAndChatMenuExposeSideChatWithTheSharedShortcut() throws {
        let newTab = try source("Views/WorkspaceNewTabPage.swift")
        XCTAssertTrue(newTab.contains("tool(\"Side Chat\""))
        XCTAssertTrue(try XCTUnwrap(newTab.range(of: "tool(\"Side Chat\"")).lowerBound >
            XCTUnwrap(newTab.range(of: "tool(\"Git changes\"")).lowerBound)
        XCTAssertTrue(newTab.contains("openSideChat(from:"))
        XCTAssertTrue(newTab.contains("WorkspaceShortcut.sideChat.hint"))
        let menu = try source("App/WorkspaceCommands.swift")
        let chatMenu = try XCTUnwrap(menu.range(of: "CommandMenu(\"Chat\")"))
        let browserMenu = try XCTUnwrap(menu.range(of: "CommandMenu(\"Browser\")"))
        XCTAssertTrue(menu[chatMenu.upperBound..<browserMenu.lowerBound].contains("WorkspaceShortcut.sideChat.binding"))
        XCTAssertTrue(try source("Views/FusionSettingsView.swift")
            .contains("shortcutGuideRow(\"Ask in Side Chat\", keys: WorkspaceShortcut.sideChat.hint"))
        for path in ["Views/WorkspaceRootView.swift", "Views/WorkspaceChatControls.swift",
                     "Views/ChatPaneView.swift"] {
            XCTAssertFalse(try source(path).contains("openSideChat(from:"), path)
        }
        XCTAssertFalse(try source("Views/WorkspacePaneView.swift").contains("NativeSideChatView("))
    }

    func testSideChatHeaderExplainsContextAndRecoverableClose() throws {
        let header = try source("Views/NativeSideChatView.swift")
        XCTAssertTrue(header.contains("Text(\"Knows this chat. Nothing here is added to it.\")"))
        XCTAssertTrue(header.contains("Button(\"Keep as Chat\") { workspace.keepSideChat() }"))
        XCTAssertTrue(header.contains("Label(\"Close Side Chat\", systemImage: \"xmark\")"))
        XCTAssertTrue(header.contains(".help(\"Close Side Chat. Reopen it until Fusion quits.\")"))
        XCTAssertTrue(header.contains("workspace.requestCloseSideChat()"))
        let root = try source("Views/WorkspaceRootView.swift")
        let titlebar = try XCTUnwrap(root.components(separatedBy: "private func toggleTools()").last)
        let toggle = try XCTUnwrap(titlebar.components(separatedBy: "@ViewBuilder").first)
        XCTAssertTrue(toggle.contains("workspace.setPanelCollapsed(true)"))
        XCTAssertTrue(toggle.contains("else if workspace.canToggleWorkPanel"))
        XCTAssertFalse(toggle.contains("workspace.setPanelSideChatPresented(false)"),
                       "The store must see the visible Side Chat before hiding the panel")
    }

    private func source(_ path: String) throws -> String {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac")
        return try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
    }
}
