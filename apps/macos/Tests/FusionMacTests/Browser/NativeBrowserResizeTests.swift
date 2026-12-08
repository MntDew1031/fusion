import AppKit
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserResizeTests: XCTestCase {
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
