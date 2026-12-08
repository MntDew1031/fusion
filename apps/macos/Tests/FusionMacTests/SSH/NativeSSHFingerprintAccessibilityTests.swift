import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeSSHFingerprintAccessibilityTests: XCTestCase {
    func testTrustAndReplacementRowsExposeFullFingerprintAsAXValue() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let first = fixtureKey(byte: 1)
        let second = fixtureKey(byte: 2)
        let host = NSHostingView(rootView: VStack {
            NativeSSHHostsSheet.fingerprint("Presented key", first)
            NativeSSHHostsSheet.fingerprint("Pinned key", first)
            NativeSSHHostsSheet.fingerprint("New key", second)
        })
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 560, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "SSH fingerprint AX \(UUID())"
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()
        for (title, key) in [("Presented key", first), ("Pinned key", first), ("New key", second)] {
            let label = "\(title) · \(key.algorithm)"
            let deadline = ContinuousClock.now + .seconds(5)
            var element: AXUIElement?
            repeat {
                element = try sidebarCleanupFindAX(windowTitle: window.title, label: label)
                if element == nil { try await Task.sleep(for: .milliseconds(50)) }
            } while element == nil && ContinuousClock.now < deadline
            let row = try XCTUnwrap(element, "Missing fingerprint row \(label)")
            var value: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(row, kAXValueAttribute as CFString, &value)
            XCTAssertEqual(value as? String, key.fingerprint)
        }
    }

    private func fixtureKey(byte: UInt8) -> NativeSSHHostKey {
        let algorithm = "ssh-ed25519"
        let data = Data([0, 0, 0, UInt8(algorithm.utf8.count)] + Array(algorithm.utf8) +
                        [0, 0, 0, 32] + Array(repeating: byte, count: 32))
        return NativeSSHHostKey(algorithm: algorithm, key: data.base64EncodedString())
    }
}
