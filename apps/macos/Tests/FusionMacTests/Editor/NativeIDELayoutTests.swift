import XCTest
@testable import FusionMac

final class NativeIDELayoutTests: XCTestCase {
    func testCompactPanesRetainEditorInsteadOfForcingExplorerOverflow() {
        for width in [280.0, 400, 500, 560] {
            XCTAssertFalse(NativeIDELayout(availableWidth: width, preferredExplorerWidth: 210).supportsExplorer)
        }
        for width in [561.0, 600, 760, 1400] {
            let layout = NativeIDELayout(availableWidth: width, preferredExplorerWidth: 10000)
            XCTAssertTrue(layout.supportsExplorer)
            XCTAssertGreaterThanOrEqual(width - layout.explorerWidth - 1, NativeIDELayout.minimumEditorWidth)
            XCTAssertLessThanOrEqual(layout.explorerWidth, 360)
        }
    }

    func testRememberedExplorerWidthClampsToCurrentWindowWithoutChangingPreference() {
        let wide = NativeIDELayout(availableWidth: 1200, preferredExplorerWidth: 340)
        let compact = NativeIDELayout(availableWidth: 620, preferredExplorerWidth: 340)
        XCTAssertEqual(wide.explorerWidth, 340)
        XCTAssertEqual(compact.explorerWidth, 219)
        XCTAssertEqual(compact.preferredExplorerWidth, 340)
        XCTAssertEqual(NativeIDELayout(availableWidth: 1200, preferredExplorerWidth: 10000).explorerWidth, 360)
        XCTAssertEqual(NativeIDELayout(availableWidth: 620, preferredExplorerWidth: 180).explorerWidth, 180)
        XCTAssertEqual(NativeIDELayout(availableWidth: 760, preferredExplorerWidth: -.infinity).explorerWidth, 260)
        XCTAssertEqual(NativeIDELayout(availableWidth: 760, preferredExplorerWidth: 0).explorerWidth, 260)
        XCTAssertEqual(NativeIDELayout(availableWidth: 760, preferredExplorerWidth: 160).explorerWidth, 160)
        XCTAssertEqual(NativeIDELayout(availableWidth: 760, preferredExplorerWidth: -10).explorerWidth, 260)
    }

    func testExactBoundaryKeepsExplorerAndClampsDefaultToMinimum() {
        let layout = NativeIDELayout(availableWidth: 561, preferredExplorerWidth: 0)
        XCTAssertTrue(layout.supportsExplorer)
        XCTAssertEqual(layout.explorerWidth, 160)
        XCTAssertEqual(layout.explorerWidth, NativeIDELayout.minimumExplorerWidth)
        XCTAssertGreaterThanOrEqual(layout.availableWidth - layout.explorerWidth, NativeIDELayout.minimumEditorWidth)
        XCTAssertEqual(layout.availableWidth - layout.explorerWidth, 401)
    }

    func testBelowBoundaryKeepsExplorerUnavailableEvenAtMinimumPreferredWidth() {
        let layout = NativeIDELayout(availableWidth: 560, preferredExplorerWidth: NativeIDELayout.minimumExplorerWidth)
        XCTAssertEqual(layout.preferredExplorerWidth, NativeIDELayout.minimumExplorerWidth)
        XCTAssertEqual(layout.availableWidth, 560)
        XCTAssertFalse(layout.supportsExplorer)
    }
}
