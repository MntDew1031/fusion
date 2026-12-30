import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserResizeTests: XCTestCase {
    func testResponsivePageGetsTheActualBrowserPaneWidthWithNavigationVisible() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        defer { _ = workspace.finishNativeClose() }
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let browser = try XCTUnwrap(workspace.browsers.session(for: paneID))
        let host = NSHostingView(rootView: LocalPreviewActiveSessionView(
            workspace: workspace, paneID: paneID, session: browser))
        let window = NSWindow(contentRect: .init(x: -2000, y: -2000, width: 420, height: 440),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        let page = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{margin:0}header{display:flex;justify-content:space-between}</style>
        <header><span>Sample page</span><button id="end">Right edge</button></header>
        """
        browser.webView.loadHTMLString(page, baseURL: URL(string: "http://127.0.0.1/fixture"))
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.currentURL == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNotNil(browser.currentURL)
        for width in [CGFloat(420), 286] {
            window.setContentSize(.init(width: width, height: 440))
            try await settle(host)
            let raw = try await browser.webView.evaluateJavaScript(
                "[innerWidth, document.documentElement.scrollWidth, document.querySelector('#end').getBoundingClientRect().right]")
            let sizes = try XCTUnwrap(raw as? [Double])
            XCTAssertEqual(sizes.count, 3)
            XCTAssertEqual(browser.webView.bounds.width, width, accuracy: 2, "The toolbar must not widen the browser")
            XCTAssertEqual(sizes[0], width, accuracy: 2)
            XCTAssertEqual(sizes[1], width, accuracy: 2)
            XCTAssertEqual(sizes[2], width, accuracy: 2, "The right edge is inside the visible pane")
        }
    }

    func testResizeChangesActualViewportAfterSavedPanelWidth() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        try await settle(fixture.container)
        let browser = try XCTUnwrap(fixture.workspace.browsers.session(for: fixture.paneID))
        XCTAssertTrue(browser.webView.window === fixture.window)
        XCTAssertGreaterThan(browser.webView.bounds.width, 300)
        let resize = try XCTUnwrap(browser.performBrowserResize)
        try resize(600, 500)
        try await settle(fixture.container)
        XCTAssertEqual(browser.webView.bounds.width, 600, accuracy: 1)
        XCTAssertEqual(browser.webView.bounds.height, 500, accuracy: 1)
    }

    func testClampedViewportIsRefusedWithoutChangingWindowOrPanel() async throws {
        let fixture = try makeFixture()
        defer { fixture.close() }
        try await settle(fixture.container)
        let browser = try XCTUnwrap(fixture.workspace.browsers.session(for: fixture.paneID))
        let initialWindow = fixture.window.frame
        let initialViewport = browser.webView.bounds.size
        let resize = try XCTUnwrap(browser.performBrowserResize)
        XCTAssertThrowsError(try resize(240, 500))
        try await settle(fixture.container)
        XCTAssertEqual(fixture.window.frame, initialWindow)
        XCTAssertEqual(browser.webView.bounds.size, initialViewport)
    }

    @MainActor private struct Fixture {
        let workspace: WorkspaceStore
        let paneID: UUID
        let container: NativePaneScrollView.PaneScrollContainer
        let window: NSWindow

        func close() {
            window.orderOut(nil)
            _ = workspace.finishNativeClose()
        }
    }

    private func makeFixture() throws -> Fixture {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        workspace.add(.browser)
        let paneID = workspace.layout.focusedPaneID
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_200, height: 750),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        container.configure(workspace: workspace, preferredWidth: 480)
        return Fixture(workspace: workspace, paneID: paneID, container: container, window: window)
    }

    private func settle(_ view: NSView) async throws {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        view.layoutSubtreeIfNeeded()
    }
}
