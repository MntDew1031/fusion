import AppKit
import CryptoKit
import SwiftUI
import WebKit
import XCTest
@testable import FusionMac

@MainActor final class NativeBrowserRefinePicturesTests: XCTestCase {
    func testBrowserWidthAndEditReviewInBothAppearances() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_REFINE_PICTURES"] else {
            throw XCTSkip("The guarded browser and edit proof supplies a disposable picture directory.")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        let fixture = output.deletingLastPathComponent().appendingPathComponent("review-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let original = "trail = open\n"
        try Data(original.utf8).write(to: fixture.appendingPathComponent("trail.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: fixture, allowsEditing: true, protectedPaths: .init(protectedRoots: []))
        let hash = SHA256.hash(data: Data(original.utf8)).map { String(format: "%02x", $0) }.joined()
        let review = try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(), grantID: host.grantID,
            toolName: "editFile", arguments: .init(path: "trail.txt", expectedHash: hash, oldText: "open", newText: "closed")))
        let page = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>
        :root{color-scheme:light dark;font:16px system-ui;background:Canvas;color:CanvasText}
        *{box-sizing:border-box}body{margin:0}header{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:16px 18px;border-bottom:1px solid GrayText}
        main{padding:18px}h1{font-size:25px;margin:0 0 8px}p{max-width:36ch;line-height:1.55}
        a{color:LinkText}header strong{font-size:14px}article{border:1px solid GrayText;border-radius:8px;padding:15px;margin-top:15px}
        </style>
        <header><strong>Washington coffee guide</strong><a href="#hours">Hours</a></header>
        <main><h1>Cedar Cafe</h1><p>Espresso and pastries from a neighborhood shop in this sample page.</p>
        <article id="hours"><strong>Opening hours</strong><p>Monday to Friday, 7 am to 4 pm.</p></article></main>
        """
        for dark in [false, true] {
            let appearance = dark ? "dark" : "light"
            let appearanceName: NSAppearance.Name = dark ? .darkAqua : .aqua
            let reviewView = NativeAgentMutationReviewView(review: review, decide: { _ in }, stop: {})
            let reviewHost = NSHostingView(rootView: reviewView.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background).environment(\.colorScheme, dark ? .dark : .light))
            let reviewWindow = window(for: reviewHost, width: 630, height: 410, appearance: appearanceName)
            defer { reviewWindow.close() }
            try await save(reviewHost, to: output.appendingPathComponent("edit-review-\(appearance).png"))

            let workspace = WorkspaceStore()
            workspace.add(.browser)
            let paneID = workspace.layout.focusedPaneID
            let tab = try XCTUnwrap(workspace.browsers.session(for: paneID))
            let content = LocalPreviewActiveSessionView(workspace: workspace, paneID: paneID, session: tab)
            let browserHost = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light))
            let browserWindow = window(for: browserHost, width: 390, height: 500, appearance: appearanceName)
            defer { browserWindow.close(); _ = workspace.finishNativeClose() }
            try await save(browserHost, to: output.appendingPathComponent("browser-empty-\(appearance).png"))
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1/coffee"))
            tab.webView.loadHTMLString(page, baseURL: url)
            let deadline = ContinuousClock.now + .seconds(8)
            while !tab.canAllowBrowserAgent && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(tab.canAllowBrowserAgent, tab.navigationIssue ?? "The test page did not settle")
            try tab.allowBrowserAgentOnCurrentSite(tabScoped: true)
            let run = try tab.beginBrowserAgentRun()
            let snapshot = try await tab.browserSnapshot(for: run)
            XCTAssertTrue(snapshot.page.text.contains("Cedar Cafe"))
            let metrics = try await tab.webView.evaluateJavaScript(
                "[innerWidth,document.documentElement.scrollWidth,window.devicePixelRatio]") as? [Double]
            let sizes = try XCTUnwrap(metrics)
            XCTAssertEqual(sizes.count, 3)
            XCTAssertEqual(sizes[0], tab.webView.bounds.width, accuracy: 2)
            XCTAssertEqual(sizes[1], sizes[0], accuracy: 2, "Right-aligned page content must fit the pane")
            try await save(browserHost, to: output.appendingPathComponent("browser-working-\(appearance).png"), page: tab.webView)
        }
    }

    private func window(for content: NSView, width: CGFloat, height: CGFloat, appearance: NSAppearance.Name) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = content
        window.orderBack(nil)
        return window
    }

    private func save(_ host: NSView, to path: URL, page: WKWebView? = nil) async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let page {
            // The WebKit renderer is out of process and may be absent from AppKit's
            // view cache. Use its live rendering of the same on-screen rectangle.
            let pageImage = try await page.takeSnapshot(configuration: nil)
            var rectangle = page.convert(page.bounds, to: host)
            if host.isFlipped { rectangle.origin.y = host.bounds.height - rectangle.maxY }
            NSGraphicsContext.saveGraphicsState()
            if let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                NSGraphicsContext.current = context
                pageImage.draw(in: rectangle)
                context.flushGraphics()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: path)
    }
}
