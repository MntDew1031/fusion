import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Geometry/captures only; interactive acceptance uses the private QA app.
/// XCTest's hosted SwiftUI view exposes an empty accessibility tree on this SDK.
@MainActor final class ChatToolSourceActionVisualTests: XCTestCase {
    func testCollapsedSourceActionsFitNarrowAndWideLayouts() async throws {
        let root = ProcessInfo.processInfo.environment["FUSION_SOURCE_ACTION_CAPTURES"]
            .map { URL(fileURLWithPath: $0).standardizedFileURL }
        if let root {
            guard DisposableTestRoot.isCapturePath(root.path, prefix: "fusion-source-action-") else {
                return XCTFail("Capture destination must be a dedicated disposable source-action fixture")
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let outputs = [
            "  File \"src/calculator.py\", line 14, in total\nAssertionError: expected 12, received 10",
            "  File \"tests/test calculator.py\", line 23, in test_total\n  File \"src/a deliberately long folder name/calculator.py\", line 14, in total\nAssertionError: expected 12, received 10",
            "Unsupported location remains readable: /outside/project.py:5",
        ]
        let rows = try outputs.enumerated().map { index, output in
            ChatToolRowPresentation(record: try NativeChatToolRecord(
                executionID: "synthetic-source-action", callID: "call-\(index)", sequence: index + 1,
                toolName: "runCommand", relativePath: ".", requestedAtMilliseconds: 1,
                outcome: NativeChatToolOutcome(status: .failed, observedAtMilliseconds: 2,
                    exitCode: 1, output: NativeChatToolOutput(observedUTF8: output)), delivery: .delivered),
                executionStatus: .complete)
        }
        _ = NSApplication.shared
        for (width, scheme, name) in [(CGFloat(600), ColorScheme.dark, "wide-dark"),
                                      (CGFloat(260), .dark, "narrow-dark"),
                                      (CGFloat(600), .light, "wide-light")] {
            let host = NSHostingView(rootView: ChatToolHistoryView(rows: rows, sourceLocations: { record in
                ChatToolSourceLocation.parse(output: record.outcome?.output?.excerpt ?? "", isTruncated: false,
                    commandDirectory: ".", projectRootPath: "/synthetic-project")
            }, openSource: { _, _ in })
                .padding(16).frame(width: width, height: 430, alignment: .topLeading)
                .background(Spectrum.surface).environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 430),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
            XCTAssertLessThanOrEqual(host.fittingSize.height, 430)
            if let root {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: root.appendingPathComponent(name + ".png"))
            }
        }
    }
}
