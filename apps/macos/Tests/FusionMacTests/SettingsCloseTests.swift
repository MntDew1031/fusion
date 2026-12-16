import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class SettingsCloseTests: XCTestCase {
    func testSettingsExposesNativeCloseAtSupportedWidths() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let suite = "FusionSettingsClose-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(NativeSettingsTab.general.rawValue, forKey: NativeSettingsTab.storageKey)

        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let root = FusionSettingsView(notificationStatus: { .authorized })
                .defaultAppStorage(defaults)
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 720, height: 560),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Settings close \(appearance.rawValue) \(UUID())"
            window.appearance = NSAppearance(named: appearance)
            window.contentView = NSHostingView(rootView: root)
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }

            for width: CGFloat in [720, 840, 1024] {
                window.setContentSize(CGSize(width: width, height: 560))
                let close = try await nativeAXCloseButton(in: window)
                XCTAssertTrue(window.styleMask.contains(.closable), "Native Command-W close must be enabled")
                let nativeClose = try XCTUnwrap(window.standardWindowButton(.closeButton))
                XCTAssertTrue(nativeClose.isEnabled)
                XCTAssertFalse(nativeClose.isHidden)
                XCTAssertTrue(nativeClose.window === window)
                if let minimize = window.standardWindowButton(.miniaturizeButton),
                   let zoom = window.standardWindowButton(.zoomButton) {
                    XCTAssertLessThan(nativeClose.frame.minX, minimize.frame.minX)
                    XCTAssertLessThan(minimize.frame.minX, zoom.frame.minX)
                }
                var enabled: CFTypeRef?
                XCTAssertEqual(AXUIElementCopyAttributeValue(close, kAXEnabledAttribute as CFString, &enabled), .success)
                XCTAssertEqual(enabled as? Bool, true)
                let position = try sidebarCleanupAXPosition(close)
                let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
                let point = CGPoint(x: position.x, y: screenTop - position.y)
                XCTAssertTrue(window.frame.contains(point), "Native close must remain inside the titlebar")
                XCTAssertLessThan(position.x - window.frame.minX, 48)
            }
            window.performClose(nil)
            XCTAssertFalse(window.isVisible, "The native close action must dismiss Settings")
        }
    }

    private func nativeAXCloseButton(in window: NSWindow) async throws -> AXUIElement {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            let application = AXUIElementCreateApplication(getpid())
            var windowsValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windowsValue) == .success,
               let windows = windowsValue as? [AXUIElement] {
                for candidate in windows {
                    var title: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(candidate, kAXTitleAttribute as CFString, &title) == .success,
                          title as? String == window.title else { continue }
                    var close: CFTypeRef?
                    if AXUIElementCopyAttributeValue(candidate, kAXCloseButtonAttribute as CFString, &close) == .success,
                       let close, CFGetTypeID(close) == AXUIElementGetTypeID() {
                        return close as! AXUIElement
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "Settings native AXCloseButton was not visible")
    }
}
