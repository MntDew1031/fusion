import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceSidebarAccessoryTests: XCTestCase {
    func testReplacementBindingLeavesFormerOwnerUnchanged() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 960, height: 600),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Sidebar binding \(UUID())"
        defer { window.orderOut(nil); window.close() }
        var former = NavigationSplitViewVisibility.all
        var current = NavigationSplitViewVisibility.all
        WorkspaceSidebarAccessory.install(in: window, visibility: Binding(get: { former }, set: { former = $0 }))
        WorkspaceSidebarAccessory.install(in: window, visibility: Binding(get: { current }, set: { current = $0 }))
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()
        try await Task.sleep(for: .milliseconds(100))
        let control = try XCTUnwrap(sidebarCleanupFindAX(
            windowTitle: window.title, label: "Hide Sidebar", role: kAXButtonRole))
        XCTAssertEqual(AXUIElementPerformAction(control, kAXPressAction as CFString), .success)
        XCTAssertEqual(current, .detailOnly)
        XCTAssertEqual(former, .all)
        XCTAssertEqual(window.titlebarAccessoryViewControllers.count, 1)
    }

    func testRepeatedAttachmentKeepsOneAccessoryBesideTrafficLights() throws {
        for fullSize in [false, true] {
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 960, height: 600),
                styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            if fullSize { WorkspaceRootView.configureWindowChrome(window) }
            var visibility = NavigationSplitViewVisibility.all
            let binding = Binding(get: { visibility }, set: { visibility = $0 })
            WorkspaceSidebarAccessory.install(in: window, visibility: binding)
            WorkspaceSidebarAccessory.install(in: window, visibility: binding)
            XCTAssertEqual(window.titlebarAccessoryViewControllers.count, 1)
            let accessory = try XCTUnwrap(window.titlebarAccessoryViewControllers.first)
            XCTAssertTrue(accessory is WorkspaceSidebarAccessory)
            XCTAssertEqual(accessory.layoutAttribute, .left)
            XCTAssertEqual(accessory.view.frame.width, Spectrum.Metric.railControl)
            let zoom = try XCTUnwrap(window.standardWindowButton(.zoomButton))
            window.contentView?.layoutSubtreeIfNeeded()
            let buttonFrame = accessory.view.convert(accessory.view.bounds, to: nil)
            let zoomFrame = zoom.convert(zoom.bounds, to: nil)
            XCTAssertGreaterThanOrEqual(buttonFrame.minX, zoomFrame.maxX)
            XCTAssertLessThanOrEqual(buttonFrame.minX - zoomFrame.maxX, Spectrum.Metric.railControl)
            XCTAssertGreaterThan(buttonFrame.midY, window.contentLayoutRect.maxY)
        }
    }
}
