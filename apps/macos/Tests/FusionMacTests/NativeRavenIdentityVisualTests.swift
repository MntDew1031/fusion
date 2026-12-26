import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeRavenIdentityVisualTests: XCTestCase {
    func testSettingsSaveAndResetThroughNativeControls() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let pixels = try RavenIdentityFixture.png()
        let client = IdentityFixtureClient(RavenIdentityFixture.profile(name: "Juniper", png: pixels), png: pixels)
        let scope = try RavenIdentityFixture.grant().session.credentialKey
        let store = NativeAccountRavenIdentityStore()
        store.bind(scope: scope, grantID: UUID(), support: true, client: client)
        try await RavenIdentityFixture.wait { store.isOnline && store.presentation(for: scope).picture != nil }
        let view = Form {
            Section("Raven’s name and picture") {
                NativeRavenIdentitySettings(store: store, credential: scope)
            }
        }
        .formStyle(.grouped)
        let window = host(view, width: 520)
        defer { window.close() }

        try await capture(view, "identity-settings")
        window.makeKeyAndOrderFront(nil)
        let field = try await element("settings.ravenIdentity.name", aliases: ["Name", "Juniper"],
                                      role: kAXTextFieldRole, in: window)
        try type("Cedar", into: field, in: window)
        try await press("settings.ravenIdentity.save", titled: "Save Name", in: window)
        try await RavenIdentityFixture.wait { store.presentation(for: scope).name == "Cedar" && !store.isSaving }
        try await press("settings.ravenIdentity.reset", titled: "Reset to Raven", in: window)
        try await RavenIdentityFixture.wait { store.presentation(for: scope).name == "Raven" && !store.isSaving }
        XCTAssertNil(store.presentation(for: scope).picture)
        try await capture(view, "identity-default")
    }

    private func host(_ content: some View, width: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: width, height: 325),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Raven identity fixture " + UUID().uuidString
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func element(_ label: String, aliases: [String], role: String, in window: NSWindow) async throws -> AXUIElement {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            for candidate in [label] + aliases {
                if let item = try sidebarCleanupFindAX(windowTitle: window.title, label: candidate, role: role) { return item }
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "Missing \(label)")
    }

    private func press(_ label: String, titled title: String, in window: NSWindow) async throws {
        let button = try await element(label, aliases: [title], role: kAXButtonRole, in: window)
        var enabled: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(button, kAXEnabledAttribute as CFString, &enabled), .success)
        XCTAssertTrue(enabled as? Bool == true, label)
        XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success, label)
    }

    private func type(_ text: String, into field: AXUIElement, in window: NSWindow) throws {
        let origin = try sidebarCleanupAXPosition(field)
        var rawSize: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(field, kAXSizeAttribute as CFString, &rawSize), .success)
        let value = try XCTUnwrap(rawSize)
        XCTAssertEqual(CFGetTypeID(value), AXValueGetTypeID())
        var size = CGSize.zero
        XCTAssertTrue(AXValueGetValue(value as! AXValue, .cgSize, &size))
        let top = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let point = window.convertPoint(fromScreen: .init(x: origin.x + size.width / 2, y: top - origin.y - size.height / 2))
        func click(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0))
        }
        window.becomeKey()
        window.postEvent(try click(.leftMouseUp), atStart: true)
        window.sendEvent(try click(.leftMouseDown))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView, "Clicking Name should focus its editor")
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    private func capture(_ content: some View, _ name: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_RAVEN_IDENTITY_CAPTURES"],
              path.hasPrefix("/"), path != "/" else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        for (width, suffix) in [(520.0, "standard"), (370.0, "narrow")] {
            for (appearance, scheme) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                let window = host(content, width: width)
                defer { window.close() }
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(180))
                let view = try XCTUnwrap(window.contentView)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("\(name)-\(suffix)-\(scheme).png"))
            }
        }
    }
}
