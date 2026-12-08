import AppKit
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import FusionMac

@MainActor
final class Native73PWarningVisualTests: XCTestCase {
    func testFullAccessWarningInBothAppearancesAtPointOneScale() async throws {
        let path = ProcessInfo.processInfo.environment["FUSION_73P_CAPTURES"]
        if let path {
            XCTAssertTrue(DisposableTestRoot.isCapturePath(path, prefix: "fusion-73p-"))
            guard DisposableTestRoot.isCapturePath(path, prefix: "fusion-73p-") else { return }
        }
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)

        for (label, scheme, appearance) in [
            ("light", ColorScheme.light, NSAppearance.Name.aqua),
            ("dark", ColorScheme.dark, NSAppearance.Name.darkAqua)
        ] {
            let hosting = NSHostingView(rootView: NativeFullAccessConfirmationView(
                onCancel: { XCTFail("Capture must not dismiss the dialog") },
                onConfirm: { XCTFail("Capture must not enable Full access") }
            ).environment(\.colorScheme, scheme).background(Spectrum.surface))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 225),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Fusion QA"
            window.appearance = NSAppearance(named: appearance)
            window.contentView = hosting
            window.center()
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            try await Task.sleep(for: .milliseconds(250))
            hosting.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            let cancel = try XCTUnwrap(window.accessibilityDefaultButton() as? NSButton)
            XCTAssertEqual(cancel.accessibilityIdentifier(), "chat.fullAccessConfirm.cancel")
            XCTAssertEqual(cancel.title, "Cancel")

            guard let path else { continue }
            let scale = max(window.backingScaleFactor, 2.0)
            let cgImage: CGImage
            if CGPreflightScreenCaptureAccess() {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                let fixtureWindow = try XCTUnwrap(content.windows.first {
                    Int($0.windowID) == window.windowNumber &&
                        $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
                })
                let config = SCStreamConfiguration()
                config.width = max(Int((fixtureWindow.frame.width * window.backingScaleFactor * 0.1).rounded()), 1)
                config.height = max(Int((fixtureWindow.frame.height * window.backingScaleFactor * 0.1).rounded()), 1)
                config.showsCursor = false
                cgImage = try await SCScreenshotManager.captureImage(
                    contentFilter: SCContentFilter(desktopIndependentWindow: fixtureWindow), configuration: config)
                XCTAssertEqual(cgImage.width, config.width)
                XCTAssertEqual(cgImage.height, config.height)
            } else {
                // Runner without macOS Screen Recording TCC: render the live synthetic NSWindow view hierarchy at 0.1x.
                let view = window.contentView?.superview ?? hosting
                let targetWidth = max(Int((view.bounds.width * scale * 0.1).rounded()), 1)
                let targetHeight = max(Int((view.bounds.height * scale * 0.1).rounded()), 1)
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                let fullBitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: fullBitmap)
                let fullImage = try XCTUnwrap(fullBitmap.cgImage)
                let ctx = try XCTUnwrap(CGContext(
                    data: nil, width: targetWidth, height: targetHeight,
                    bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
                ctx.interpolationQuality = .high
                ctx.draw(fullImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
                cgImage = try XCTUnwrap(ctx.makeImage())
            }
            let url = URL(fileURLWithPath: path).appendingPathComponent("warning-\(label)-0.1.png")
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, cgImage, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            print("Full access warning \(label): AX default button Cancel; capture \(cgImage.width) × \(cgImage.height) pixels at 0.1 scale.")
        }
    }
}
