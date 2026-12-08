import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentCommandReviewViewTests: XCTestCase {
    func test75CLongCommandWrapsAtTheReviewWidthAndKeepsEveryCharacterSelectable() async throws {
        _ = NSApplication.shared
        let command = "printf '%s\\n' " + String(repeating: "a-very-long-unbroken-command-argument", count: 24)
        let review = NativeAgentCommandReview(id: UUID(), command: command,
            projectRootPath: "/private/tmp/Synthetic Review", workingDirectory: ".", timeoutSeconds: 30)
        let host = NSHostingView(rootView: NativeAgentCommandReviewView(review: review, resolve: { _ in }, stop: {})
            .frame(width: 560, height: 560))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 560),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(scrollViews(in: host).first {
            ($0.documentView as? NSTextView)?.accessibilityLabel() == "Complete command to run"
        })
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        let container = try XCTUnwrap(text.textContainer)
        let layout = try XCTUnwrap(text.layoutManager)
        layout.ensureLayout(for: container)
        XCTAssertEqual(text.string, command)
        XCTAssertTrue(text.isSelectable)
        XCTAssertFalse(text.isEditable)
        XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertFalse(text.isHorizontallyResizable)
        XCTAssertTrue(container.widthTracksTextView)
        XCTAssertLessThanOrEqual(container.containerSize.width, scroll.contentSize.width)
        var lines = 0
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, _, _ in lines += 1 }
        XCTAssertGreaterThan(lines, 3, "The entire command must wrap, including a long word, rather than scroll sideways")
        text.setSelectedRange(NSRange(location: 0, length: (command as NSString).length))
        XCTAssertEqual(text.selectedRange().length, (command as NSString).length)
    }

    func testProjectRootSurfaceContainsCompleteSelectablePath() throws {
        let path = "/private/tmp/" + String(repeating: "similarly-named-parent/", count: 16) + "workspace"
        let review = NativeAgentCommandReview(id: UUID(), command: "printf ready",
            projectRootPath: path, workingDirectory: "src/deep", timeoutSeconds: 30)
        let sheet = NativeAgentCommandReviewView(review: review, resolve: { _ in }, stop: {})
        let rootText = sheet.projectRootText
        XCTAssertEqual(rootText.text, path)
        XCTAssertEqual(rootText.accessibilityTitle, "Complete project folder path")

        let scroll = NativeAgentReviewText.makeScrollView(text: rootText.text,
            accessibilityTitle: rootText.accessibilityTitle)
        let contents = try XCTUnwrap(scroll.documentView as? NSTextView)
        XCTAssertEqual(contents.string, path)
        XCTAssertTrue(contents.isSelectable)
        XCTAssertFalse(contents.isEditable)
        XCTAssertTrue(scroll.hasHorizontalScroller)
        XCTAssertEqual(contents.accessibilityLabel(), "Complete project folder path")
    }

    /// Fixture geometry and pixels only; this does not approve or execute a command.
    func testHostedReviewFitsAndShowsCompleteRootAtModalWidths() async throws {
        let captureRoot = ProcessInfo.processInfo.environment["FUSION_COMMAND_REVIEW_CAPTURES"]
            .map { URL(fileURLWithPath: $0).standardizedFileURL }
        if let captureRoot {
            guard DisposableTestRoot.isCapturePath(captureRoot.path, prefix: "fusion-command-review-") else {
                return XCTFail("Capture destination must be a dedicated disposable command-review fixture")
            }
            try FileManager.default.createDirectory(at: captureRoot, withIntermediateDirectories: true)
        }

        let longParent = "/private/tmp/" + String(repeating: "shared project segment/", count: 12)
        let cases: [(CGFloat, CGFloat, ColorScheme, String, String)] = [
            (680, 416, .dark, "normal-dark", "/private/tmp/Project With Spaces"),
            (680, 416, .light, "normal-light", "/private/tmp/Project With Spaces"),
            (560, 416, .dark, "long-a-dark", longParent + "team A/workspace"),
            (560, 416, .light, "long-b-light", longParent + "team B/workspace"),
            (560, 400, .dark, "node-short-dark", "/private/tmp/Node Fixture"),
        ]
        _ = NSApplication.shared
        for (width, height, scheme, name, path) in cases {
            var review = NativeAgentCommandReview(id: UUID(), command: "python3 -m unittest -v",
                projectRootPath: path, workingDirectory: "src/deep", timeoutSeconds: 30)
            if name.hasPrefix("node-") {
                review = NativeAgentCommandReview(id: review.id, command: "/opt/homebrew/bin/node check.cjs",
                    projectRootPath: path, workingDirectory: ".", timeoutSeconds: 30,
                    nodeRuntime: .init(summary: "Synthetic Node runtime review; no command executes.",
                        imagePaths: ["/synthetic-runtime/node"], effectiveArguments: ["check.cjs"]))
            }
            let host = NSHostingView(rootView: NativeAgentCommandReviewView(
                review: review, resolve: { _ in }, stop: {})
                .frame(width: width, height: height)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, scheme))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.backgroundColor = .windowBackgroundColor
            window.isOpaque = true
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
            XCTAssertLessThanOrEqual(host.fittingSize.height, height)

            let rootScroll = try XCTUnwrap(scrollViews(in: host).first {
                ($0.documentView as? NSTextView)?.accessibilityLabel() == "Complete project folder path"
            })
            let rootText = try XCTUnwrap(rootScroll.documentView as? NSTextView)
            XCTAssertEqual(rootText.string, path)
            XCTAssertTrue(rootText.isSelectable)
            XCTAssertFalse(rootText.isEditable)
            XCTAssertTrue(rootScroll.hasHorizontalScroller)
            let rootFrame = rootScroll.convert(rootScroll.bounds, to: host)
            XCTAssertGreaterThan(rootFrame.width, 0)
            XCTAssertGreaterThan(rootFrame.height, 0)
            XCTAssertGreaterThanOrEqual(rootFrame.minX, -1)
            XCTAssertLessThanOrEqual(rootFrame.maxX, host.bounds.maxX + 1)
            XCTAssertGreaterThanOrEqual(rootFrame.minY, -1)
            XCTAssertLessThanOrEqual(rootFrame.maxY, host.bounds.maxY + 1)

            let bodyScroll = try XCTUnwrap(scrollViews(in: host).first {
                $0.documentView != nil && !($0.documentView is NSTextView)
            }, "A short review needs a scrolling body, separate from the approval controls")
            let bodyFrame = bodyScroll.convert(bodyScroll.bounds, to: host)
            XCTAssertGreaterThanOrEqual(bodyFrame.minY, 24)
            XCTAssertLessThanOrEqual(bodyFrame.maxY, host.bounds.maxY - 24)
            let command = try XCTUnwrap(scrollViews(in: host).compactMap { $0.documentView as? NSTextView }
                .first { $0.accessibilityLabel() == "Complete command to run" })
            XCTAssertEqual(command.string, review.command)
            XCTAssertFalse(command.isEditable)
            XCTAssertTrue(command.isSelectable)

            if name.hasPrefix("long-") {
                rootText.scrollRangeToVisible(NSRange(location: (path as NSString).length, length: 0))
                XCTAssertGreaterThan(rootScroll.contentView.bounds.minX, 0,
                    "The capture must show the differing parent and shared basename at the end of the long path")
                rootScroll.displayIfNeeded()
            }

            if let captureRoot {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: captureRoot.appendingPathComponent(name + ".png"))
                if name.hasPrefix("node-"), let document = bodyScroll.documentView {
                    bodyScroll.contentView.scroll(to: NSPoint(x: 0, y: max(0,
                        document.bounds.height - bodyScroll.contentView.bounds.height)))
                    bodyScroll.reflectScrolledClipView(bodyScroll.contentView)
                    host.displayIfNeeded()
                    let bottom = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bottom)
                    try XCTUnwrap(bottom.representation(using: .png, properties: [:]))
                        .write(to: captureRoot.appendingPathComponent(name + "-scrolled.png"))
                }
            }
        }
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        ([view as? NSScrollView].compactMap { $0 }) + view.subviews.flatMap { scrollViews(in: $0) }
    }
}
