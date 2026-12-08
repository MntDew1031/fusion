import AppKit
import ApplicationServices
import XCTest

/// Opt-in acceptance against the ordinary app, not an NSHostingView fixture.
@MainActor
final class InstalledSidebarToolbarTests: XCTestCase {
    func testInstalledWindowHasExactlyOneSidebarToggle() throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_INSTALLED_TOOLBAR"] == "1" else {
            throw XCTSkip("Requires the installed Fusion app running in a normal workspace window")
        }
        let application = try XCTUnwrap(NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.obsidian-raven.fusion.mac.app").first)
        XCTAssertEqual(application.bundleURL?.path, "/Applications/Fusion.app")
        let ax = AXUIElementCreateApplication(application.processIdentifier)
        let windows = try XCTUnwrap(read(ax, kAXWindowsAttribute) as? [AXUIElement])
        XCTAssertFalse(windows.isEmpty)

        var testedWindows = 0
        for window in windows {
            guard try read(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole else { continue }
            let children = try XCTUnwrap(read(window, kAXChildrenAttribute) as? [AXUIElement])
            guard let identifier = try read(window, kAXIdentifierAttribute) as? String,
                  identifier.hasPrefix("workspace-") else { continue }
            let traffic = try XCTUnwrap(children.first(where: {
                try read($0, kAXSubroleAttribute) as? String == kAXFullScreenButtonSubrole
            }))
            let trafficFrame = try frame(traffic)
            testedWindows += 1
            var toggles: [AXUIElement] = []
            // SwiftUI can wrap titlebar accessories in an AXHostingView group.
            // Inspect only titlebar-sized groups and AXToolbar, never documents.
            for child in children {
                let role = try read(child, kAXRoleAttribute) as? String
                if role == kAXToolbarRole {
                    toggles.append(contentsOf: try sidebarToggles(child))
                } else if role == kAXButtonRole, try isToggle(child) {
                    toggles.append(child)
                } else if role == kAXGroupRole {
                    let bounds = try frame(child)
                    if bounds.height <= 64, abs(bounds.midY - trafficFrame.midY) <= 8 {
                        toggles.append(contentsOf: try sidebarToggles(child))
                    }
                }
            }
            XCTAssertEqual(toggles.count, 1, "Expected one sidebar toggle in the real installed window")
            if toggles.count == 1 {
                let toggle = try frame(toggles[0])
                XCTAssertGreaterThanOrEqual(toggle.minX, trafficFrame.maxX)
                XCTAssertLessThanOrEqual(toggle.minX - trafficFrame.maxX, 32)
                XCTAssertLessThanOrEqual(abs(toggle.midY - trafficFrame.midY), 8)
                print("INSTALLED-SIDEBAR286 toggle=\(toggle) traffic=\(trafficFrame)")
            }
        }
        XCTAssertGreaterThan(testedWindows, 0, "An installed standard workspace window must be visible")
    }

    private func read(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
        XCTAssertEqual(AXUIElementSetMessagingTimeout(element, 0.25), .success)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success || status == .noValue || status == .attributeUnsupported else {
            throw NSError(domain: "InstalledSidebarToolbarAX", code: Int(status.rawValue))
        }
        return value
    }

    private func frame(_ element: AXUIElement) throws -> CGRect {
        let position = try XCTUnwrap(read(element, kAXPositionAttribute))
        let size = try XCTUnwrap(read(element, kAXSizeAttribute))
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else {
            throw NSError(domain: "InstalledSidebarToolbarAX", code: 2)
        }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        XCTAssertTrue(AXValueGetValue(position as! AXValue, .cgPoint, &point))
        XCTAssertTrue(AXValueGetValue(size as! AXValue, .cgSize, &dimensions))
        return CGRect(origin: point, size: dimensions)
    }

    private func isToggle(_ element: AXUIElement) throws -> Bool {
        let labels = try [kAXTitleAttribute, kAXDescriptionAttribute]
            .compactMap { try read(element, $0) as? String }
        return labels.contains { ["Hide Sidebar", "Show Sidebar", "Toggle Sidebar"].contains($0) }
    }

    private func sidebarToggles(_ toolbar: AXUIElement) throws -> [AXUIElement] {
        var pending = [toolbar]
        var visited = 0
        var toggles: [AXUIElement] = []
        while let element = pending.popLast() {
            visited += 1
            guard visited <= 256 else { throw NSError(domain: "InstalledSidebarToolbarAX", code: 1) }
            if try read(element, kAXRoleAttribute) as? String == kAXButtonRole, try isToggle(element) {
                toggles.append(element)
            }
            if let children = try read(element, kAXChildrenAttribute) as? [AXUIElement] {
                pending.append(contentsOf: children)
            }
        }
        return toggles
    }
}
