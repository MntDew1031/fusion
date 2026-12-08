import XCTest
@testable import FusionMac

final class PaneScrollGeometryTests: XCTestCase {
    func testVisiblePaneIsExactNoOpWithNegativeInsetOrigins() {
        let visible = CGRect(x: -238, y: -50, width: 1240, height: 820)
        let pane = CGRect(x: 0, y: 0, width: 280, height: 760)
        XCTAssertEqual(PaneScrollGeometry.proposedViewport(revealing: pane, from: visible), visible)
    }

    func testRightRevealAddsOnlyNeededHorizontalDelta() {
        let visible = CGRect(x: -238, y: -50, width: 1240, height: 820)
        let pane = CGRect(x: 1124, y: 0, width: 280, height: 760)
        let proposed = PaneScrollGeometry.proposedViewport(revealing: pane, from: visible)
        XCTAssertEqual(proposed.origin.x, 164)
        XCTAssertEqual(proposed.origin.y, -50)
        XCTAssertEqual(proposed.size, visible.size)
        XCTAssertEqual(proposed.maxX, pane.maxX)
    }

    func testLeftRevealPreservesNonzeroVerticalOriginAndSize() {
        let visible = CGRect(x: 400, y: 23, width: 700, height: 600)
        let pane = CGRect(x: 120, y: -20, width: 280, height: 900)
        let proposed = PaneScrollGeometry.proposedViewport(revealing: pane, from: visible)
        XCTAssertEqual(proposed.origin.x, 120)
        XCTAssertEqual(proposed.origin.y, 23)
        XCTAssertEqual(proposed.size, visible.size)
    }

    func testVerticalOverflowAloneDoesNotScroll() {
        let visible = CGRect(x: 150, y: -50, width: 700, height: 600)
        let pane = CGRect(x: 200, y: -1000, width: 280, height: 3000)
        XCTAssertEqual(PaneScrollGeometry.proposedViewport(revealing: pane, from: visible), visible)
    }

    func testFirstPaneRevealAccountsForOpaqueSidebarInset() {
        let clip = CGRect(x: 164, y: 0, width: 1240, height: 782)
        let unobscured = CGRect(x: 402, y: 0, width: 1002, height: 782)
        let firstPane = CGRect(x: 0, y: 0, width: 280, height: 782)
        let proposed = PaneScrollGeometry.proposedViewport(
            revealing: firstPane, from: clip, unobscuredViewport: unobscured
        )
        XCTAssertEqual(proposed.origin, CGPoint(x: -238, y: 0))
        XCTAssertEqual(proposed.size, clip.size)
    }

    func testLastPaneRevealAccountsForOpaqueSidebarInset() {
        let clip = CGRect(x: -238, y: -52, width: 1240, height: 782)
        let unobscured = CGRect(x: 0, y: 0, width: 1002, height: 730)
        let lastPane = CGRect(x: 1124, y: 0, width: 280, height: 730)
        let proposed = PaneScrollGeometry.proposedViewport(
            revealing: lastPane, from: clip, unobscuredViewport: unobscured
        )
        XCTAssertEqual(proposed.origin, CGPoint(x: 164, y: -52))
        XCTAssertEqual(proposed.size, clip.size)
    }
}
