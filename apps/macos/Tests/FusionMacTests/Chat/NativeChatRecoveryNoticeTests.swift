import AppKit
import SwiftUI
@testable import FusionMac
import XCTest

/// Native rendering fixture only; it does not open a profile or run recovery.
@MainActor
final class NativeChatRecoveryNoticeTests: XCTestCase {
    func testNoticeRendersLongReasonAtCompactAndNormalWidths() async throws {
        _ = NSApplication.shared
        let reason = "Fusion could not finish recovering the most recent chat change. " +
            "Your existing messages remain available while this history stays read-only."
        let cases: [(name: String, width: CGFloat, scheme: ColorScheme, recovering: Bool)] = [
            ("compact-dark", 280, .dark, false),
            ("normal-light-retrying", 600, .light, true),
        ]

        for item in cases {
            var retryCalls = 0
            let view = NativeChatRecoveryNotice(
                reason: reason,
                isRecovering: item.recovering,
                retry: { retryCalls += 1 }
            )
            .environment(\.colorScheme, item.scheme)
            .frame(width: item.width)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: item.width, height: 240),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.frame = NSRect(x: 0, y: 0, width: item.width, height: 240)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()

            let fittingHeight = ceil(host.fittingSize.height)
            XCTAssertEqual(host.fittingSize.width, item.width, accuracy: 1)
            XCTAssertGreaterThanOrEqual(fittingHeight, item.width == 280 ? 90 : 50)
            XCTAssertLessThan(fittingHeight, 200, "The compact notice should not grow into a transcript-sized panel")
            host.frame = NSRect(x: 0, y: 0, width: item.width, height: fittingHeight)
            window.setContentSize(NSSize(width: item.width, height: fittingHeight))
            host.layoutSubtreeIfNeeded()

            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let output = URL(fileURLWithPath: "/private/tmp/fusion-chat-recovery-notice-\(item.name).png")
            try data.write(to: output, options: .atomic)
            XCTAssertGreaterThan(data.count, 0)
            XCTAssertEqual(retryCalls, 0, "Rendering must not retry recovery")
        }
    }
}
