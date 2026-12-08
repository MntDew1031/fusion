import AppKit
import ApplicationServices
import Darwin
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class Native74BShortcutGuideTests: XCTestCase {
    func testGeneralSettingsOpensKeyboardShortcutGuideInLightAndDark() async throws {
        let captures = try captureRoot()
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())

        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let suite = "FusionShortcutGuide74B-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(NativeSettingsTab.general.rawValue, forKey: NativeSettingsTab.storageKey)
            defer { defaults.removePersistentDomain(forName: suite) }

            let view = FusionSettingsView()
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
                .environment(\.appearsActive, true)
                .defaultAppStorage(defaults)
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 720, height: 900),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Fusion Shortcut Guide 74B \(UUID().uuidString)"
            window.appearance = NSAppearance(named: appearance)
            window.contentView = NSHostingView(rootView: view)
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }

            let application = AXUIElementCreateApplication(getpid())
            _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            _ = try await element("Appearance", in: window)
            let guide = try await element("settings.general.keyboardShortcuts.toggle", role: kAXButtonRole, in: window)
            XCTAssertEqual(AXUIElementPerformAction(guide, kAXPressAction as CFString), .success)
            _ = try await element("settings.general.keyboardShortcuts.send", in: window)
            _ = try await element("settings.general.keyboardShortcuts.newline", in: window)
            _ = try await element("settings.general.keyboardShortcuts.commandDeck", in: window)
            _ = try await element("settings.general.keyboardShortcuts.save", in: window)

            if let captures {
                let theme = appearance == .darkAqua ? "dark" : "light"
                try await capture(window, to: captures.appendingPathComponent(
                    "settings-shortcuts-\(theme)-0.1.png"))
            }
        }
    }

    private func element(_ label: String, role: String? = nil, in window: NSWindow) async throws -> AXUIElement {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            if let found = try sidebarCleanupFindAX(windowTitle: window.title, label: label, role: role) {
                return found
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "General Settings did not expose \(label)")
    }

    private func captureRoot() throws -> URL? {
        try ProcessInfo.processInfo.environment["FUSION_74B_SHORTCUT_CAPTURES"].map { path in
            try XCTUnwrap(DisposableTestRoot.isCapturePath(path, prefix: "fusion-74b-shortcuts-")
                ? URL(fileURLWithPath: path, isDirectory: true) : nil,
                "Use a fresh physical fusion-74b-shortcuts-UUID directory for 0.1 captures")
        }
    }

    private func capture(_ window: NSWindow, to destination: URL) async throws {
        let host = try XCTUnwrap(window.contentView)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let size = host.bounds.size
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: max(1, Int(size.width * 0.1)), pixelsHigh: max(1, Int(size.height * 0.1)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path), "Use a fresh evidence directory")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: destination, options: .withoutOverwriting)
    }
}
