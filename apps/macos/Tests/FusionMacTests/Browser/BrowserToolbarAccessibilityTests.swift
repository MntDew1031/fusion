import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class BrowserToolbarAccessibilityTests: XCTestCase {
    func testHostedBrowserMenusExposeTheirControlNames() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let workspace = WorkspaceStore()
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: paneID))
        let host = NSHostingView(rootView: LocalPreviewActiveSessionView(
            workspace: workspace, paneID: paneID, session: session))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Browser toolbar AX \(UUID())"
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()

        for name in ["Browser history", "Downloads"] {
            var match: AXUIElement?
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                match = try sidebarCleanupFindAX(windowTitle: window.title,
                                                 label: name, role: kAXMenuButtonRole)
                if match == nil { try await Task.sleep(for: .milliseconds(100)) }
            } while match == nil && ContinuousClock.now < deadline
            if match == nil {
                let fallback = try sidebarCleanupFindAX(windowTitle: window.title, label: name)
                var role: CFTypeRef?
                if let fallback {
                    _ = AXUIElementCopyAttributeValue(fallback, kAXRoleAttribute as CFString, &role)
                }
                print("Browser menu AX lookup timed out: \(name), matching label role: \(role as? String ?? "none")")
            }
            let element = try XCTUnwrap(match,
                                        "Hosted native menu must expose \(name) as its accessible name")
            var description: CFTypeRef?
            XCTAssertEqual(AXUIElementCopyAttributeValue(element,
                                                         kAXDescriptionAttribute as CFString,
                                                         &description), .success)
            XCTAssertEqual(description as? String, name,
                           "The native menu description must name the action, not its SF Symbol")
        }
    }
}
