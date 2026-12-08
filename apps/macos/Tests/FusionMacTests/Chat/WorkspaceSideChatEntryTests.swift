import Foundation
import XCTest
@testable import FusionMac

final class WorkspaceSideChatEntryTests: XCTestCase {
    func testNewTabIsTheOnlySideChatLaunchSurface() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac")
        func source(_ path: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
        }
        let newTab = try source("Views/WorkspaceNewTabPage.swift")
        XCTAssertTrue(newTab.contains("tool(\"Side chat\""))
        XCTAssertTrue(try XCTUnwrap(newTab.range(of: "tool(\"Side chat\"")).lowerBound >
            XCTUnwrap(newTab.range(of: "tool(\"Git changes\"")).lowerBound)
        for path in ["Views/WorkspaceRootView.swift", "Views/WorkspaceChatControls.swift",
                     "Views/ChatPaneView.swift", "App/WorkspaceCommands.swift"] {
            XCTAssertFalse(try source(path).contains("openSideChat(from:"), path)
        }
        XCTAssertFalse(try source("Views/WorkspacePaneView.swift").contains("NativeSideChatView("))
    }
}
