import Foundation
import XCTest

final class WorkspaceDailyBriefSidebarTests: XCTestCase {
    func testOnlyTheEnabledDailyBriefHouseIsInTheIconRail() throws {
        let sidebar = try viewSource("SidebarView")
        let root = try viewSource("WorkspaceRootView")
        XCTAssertTrue(sidebar.contains(".accessibilityIdentifier(\"sidebar.rail.dailyBrief\")"))
        XCTAssertFalse(root.contains(".accessibilityIdentifier(\"homeBrief.open\")"))
        XCTAssertFalse(sidebar.contains("railButton(\"Home\", symbol: \"house\", selected: workspace.destination == .code)"))
        XCTAssertTrue(root.contains("openDailyBrief: canOpenHomeBrief ? openHomeBrief : nil"))
    }

    func testOverlayDestinationsSuppressTheRetainedChatSelection() throws {
        let sidebar = try viewSource("SidebarView")
        let start = try XCTUnwrap(sidebar.range(of: "private var currentChatID: UUID?"))
        let end = try XCTUnwrap(sidebar.range(of: "private func selectionBinding"))
        let selection = sidebar[start.upperBound..<end.lowerBound]
        XCTAssertTrue(selection.contains("!workspace.isRavenSelected"))
        XCTAssertTrue(selection.contains("!showsDailyBrief"))
        XCTAssertTrue(selection.contains("return nil"))
    }

    func testDiscoveryStateIsObservedBeforeReportingNoConnection() throws {
        let root = try viewSource("WorkspaceRootView")
        let home = try viewSource("Home/NativeHomeBriefView")
        XCTAssertTrue(root.contains(".onChange(of: homeBriefWithoutClientScenario)"))
        XCTAssertTrue(root.contains("checkConnection(checkEvents: false)"))
        XCTAssertTrue(home.contains("Daily Brief isn’t available on this server yet."))
    }

    func testUnavailablePanelTitleCanWrapAtNarrowWidths() throws {
        let home = try viewSource("Home/NativeHomeBriefView")
        let start = try XCTUnwrap(home.range(of: "private func welcomePanel"))
        let end = try XCTUnwrap(home.range(of: "private var offlineNotice"))
        let panel = home[start.upperBound..<end.lowerBound]
        XCTAssertTrue(panel.contains(".lineLimit(nil)"))
        XCTAssertTrue(panel.contains(".fixedSize(horizontal: false, vertical: true)"))
    }

    private func viewSource(_ name: String) throws -> String {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: mac.appendingPathComponent("Sources/FusionMac/Views/\(name).swift"),
                          encoding: .utf8)
    }
}
