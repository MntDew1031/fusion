import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
enum Native74CVisualEvidence {
    static func capture<Content: View>(_ view: Content, labels: [String], name: String,
                                       size: CGSize = .init(width: 620, height: 420)) async throws {
        let captures = try ProcessInfo.processInfo.environment["FUSION_74C_CONTEXT_CAPTURES"].map { path in
            try XCTUnwrap(DisposableTestRoot.isCapturePath(path, prefix: "fusion-74c-context-")
                ? URL(fileURLWithPath: path, isDirectory: true) : nil)
        }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        for (appearance, scheme, suffix) in [(NSAppearance.Name.aqua, ColorScheme.light, "light"),
                                             (.darkAqua, .dark, "dark")] {
            let host = NSHostingView(rootView: view
                .padding(16).frame(width: size.width, height: size.height, alignment: .topLeading)
                .background(Spectrum.surface)
                .environment(\.colorScheme, scheme).environment(\.appearsActive, true))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.title = "74C \(name) \(UUID())"
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            host.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            try await Task.sleep(for: .milliseconds(150))
            for label in labels {
                XCTAssertNotNil(try sidebarCleanupFindAX(windowTitle: window.title, label: label), label)
            }
            if let captures {
                let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                    pixelsWide: max(1, Int(size.width * 0.1)), pixelsHigh: max(1, Int(size.height * 0.1)),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                bitmap.size = size
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: captures.appendingPathComponent("\(name)-\(suffix)-0.1.png"), options: .withoutOverwriting)
            }
        }
    }
}
