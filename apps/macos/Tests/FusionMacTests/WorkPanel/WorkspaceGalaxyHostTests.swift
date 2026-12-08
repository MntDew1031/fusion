import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class WorkspaceGalaxyHostTests: XCTestCase {
    func testGalaxyKeepsOneMountedHostWhenMovingBetweenPanelAndFullDestination() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let code = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        let appeared = expectation(description: "Galaxy mounts once")
        appeared.assertForOverFulfill = true
        let disappeared = expectation(description: "Galaxy retires when both presentations close")
        disappeared.assertForOverFulfill = true
        var mountCount = 0
        var retirementCount = 0
        container.setGalaxyContent(.init(id: "fixture-galaxy", makeView: {
            AnyView(Text("Galaxy fixture")
                .onAppear { mountCount += 1; appeared.fulfill() }
                .onDisappear { retirementCount += 1; disappeared.fulfill() })
        }))
        window.orderFront(nil)
        func layout() {
            container.configure(workspace: workspace)
            container.needsLayout = true
            container.layoutSubtreeIfNeeded()
        }

        container.workPanelTabBar.openGalaxyTab()
        layout()
        await fulfillment(of: [appeared], timeout: 3)
        let panel = try XCTUnwrap(container.visibleGalaxyFrame)
        XCTAssertGreaterThan(panel.minX, 0)
        XCTAssertFalse(workspace.isPaneVisible(code))
        XCTAssertTrue(try XCTUnwrap(container.paneHost(for: code)).isHidden)

        workspace.select(.memory)
        layout()
        let full = try XCTUnwrap(container.visibleGalaxyFrame)
        XCTAssertGreaterThan(full.width, panel.width)
        XCTAssertEqual(full.minX, 0, accuracy: 1)
        workspace.select(.chat)
        layout()
        XCTAssertEqual(try XCTUnwrap(container.visibleGalaxyFrame).width, panel.width, accuracy: 1)
        XCTAssertEqual(mountCount, 1)
        XCTAssertEqual(retirementCount, 0)

        container.workPanelTabBar.closeGalaxyTab()
        layout()
        await fulfillment(of: [disappeared], timeout: 3)
        XCTAssertNil(container.visibleGalaxyFrame)
        XCTAssertTrue(workspace.isPaneVisible(code))
        XCTAssertEqual(retirementCount, 1)
    }
}
