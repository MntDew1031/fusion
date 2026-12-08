import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

/// Native rendering fixture; it does not prove installed language-service access.
@MainActor
final class NativeEditorProblemsViewTests: XCTestCase {
    func testProblemsPanelRendersAtNarrowAndWideDesktopWidths() async throws {
        _ = NSApplication.shared
        let report = UUID()
        let snapshot = NativeEditorProblemsSnapshot(state: .ready, reportID: report, rows: [
            .init(id: 0, message: "Cannot convert value of type 'String' to expected argument type 'Int'",
                  severity: .error, line: 12, column: 8),
            .init(id: 1, message: "Variable 'result' was never mutated; consider changing to 'let' constant",
                  severity: .warning, line: 18, column: 5)
        ], truncated: true)
        for (name, width, scheme) in [("narrow-dark", 360.0, ColorScheme.dark),
                                      ("wide-light", 700.0, ColorScheme.light)] {
            let view = NativeEditorProblemsView(snapshot: snapshot,
                fileName: "ProjectLanguageServiceCoordinator.swift", onSelect: { _, _ in }, onClose: {})
                .environment(\.colorScheme, scheme)
                .frame(width: width, height: 180)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 180),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.frame = NSRect(x: 0, y: 0, width: width, height: 180)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
            XCTAssertEqual(host.fittingSize.height, 180, accuracy: 1)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: "/private/tmp/fusion-problems-\(name).png"), options: .atomic)
            XCTAssertGreaterThan(data.count, 0)
        }
    }
}
