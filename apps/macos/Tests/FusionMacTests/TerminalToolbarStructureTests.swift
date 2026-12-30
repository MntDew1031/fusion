import Foundation
import XCTest

/// A no-session regression guard for the actual TerminalPaneView toolbar. A running
/// renderer needs a NativeTerminalSession, so this deliberately never creates one.
final class TerminalToolbarStructureTests: XCTestCase {
    func testStopIsPrimaryAndRemainingActionsHaveOneNamedMenu() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/Views/TerminalPaneView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let controlsStart = try XCTUnwrap(source.range(of: "private var controls: some View"))
        let controlsEnd = try XCTUnwrap(source.range(of: "private var introduction: some View",
                                                      range: controlsStart.upperBound..<source.endIndex))
        let controls = String(source[controlsStart.upperBound..<controlsEnd.lowerBound])

        let stop = try XCTUnwrap(controls.range(of: "Button(\"Stop\""),
                                 "Stop must remain a toolbar button")
        XCTAssertTrue(controls.contains("workspace.stopTerminal(paneID: paneID)"))
        XCTAssertTrue(controls.contains(".disabled(!workspace.canStopTerminal(paneID: paneID))"),
                      "Stop must become enabled for the active session")
        XCTAssertTrue(controls.contains(".accessibilityIdentifier(\"terminal.stop.\\(paneID)\")"),
                      "The primary Stop action must retain its accessible identity")

        let menus = controls.ranges(of: "Menu(")
        XCTAssertEqual(menus.count, 1, "All secondary Terminal actions belong in one menu")
        let menu = try XCTUnwrap(menus.first)
        let menuOpen = try XCTUnwrap(controls[menu.upperBound...].firstIndex(of: "{"))
        var depth = 0
        var menuClose: String.Index?
        for index in controls[menuOpen...].indices {
            if controls[index] == "{" { depth += 1 }
            if controls[index] == "}" {
                depth -= 1
                if depth == 0 { menuClose = index; break }
            }
        }
        let close = try XCTUnwrap(menuClose)
        XCTAssertFalse((menuOpen..<close).contains(stop.lowerBound),
                       "Stop must be a visible peer of the menu, not buried inside it")
        XCTAssertTrue(controls.contains("Terminal actions"), "The menu needs a user-facing name")
        let interrupt = try XCTUnwrap(controls.range(of: "Button(\"Interrupt\""))
        XCTAssertTrue((menuOpen..<close).contains(interrupt.lowerBound),
                      "Interrupt must remain available inside the secondary actions menu")
    }
}

private extension String {
    func ranges(of needle: String) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var cursor = startIndex
        while let range = range(of: needle, range: cursor..<endIndex) {
            result.append(range)
            cursor = range.upperBound
        }
        return result
    }
}
