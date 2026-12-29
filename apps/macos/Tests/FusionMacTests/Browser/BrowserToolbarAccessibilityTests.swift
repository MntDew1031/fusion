import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class BrowserToolbarAccessibilityTests: XCTestCase {
    func testHostedBrowserShowsOneAccessibleActionsMenuAndNoIdleAgentBar() async throws {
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

        let name = "More browser actions"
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
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Go to address"))
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Allow Agent Access"))
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Agent is using the browser"))
    }

    func testAgentStatusAppearsOnlyForAnActiveRunAndKeepsBothControls() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let active = NSHostingView(rootView: BrowserAgentAccessBar(
            isWorking: true, isUserInControl: false,
            onStop: {}, onTakeOver: {}, onHandBack: {}))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Browser status AX \(UUID())"
        window.contentView = active
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        active.layoutSubtreeIfNeeded()
        try await waitForLabels(["Agent is using the browser", "Take over", "Stop"], in: window)
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title, label: "Allow Agent Access"))

        active.rootView = BrowserAgentAccessBar(
            isWorking: false, isUserInControl: true,
            onStop: {}, onTakeOver: {}, onHandBack: {})
        active.layoutSubtreeIfNeeded()
        try await waitForLabels(["You have control", "Hand back", "Stop"], in: window)
    }

    private func waitForLabels(_ labels: [String], in window: NSWindow) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        var missing: [String]
        repeat {
            _ = window.accessibilityChildren()
            missing = try labels.filter { try sidebarCleanupFindAX(windowTitle: window.title, label: $0) == nil }
            if !missing.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        } while !missing.isEmpty && ContinuousClock.now < deadline
        XCTAssertTrue(missing.isEmpty, "Hosted controls missing: \(missing.joined(separator: ", "))")
    }
}
