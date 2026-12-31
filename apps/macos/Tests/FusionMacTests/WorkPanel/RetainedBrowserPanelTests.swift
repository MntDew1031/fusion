import AppKit
import FusionCore
import SwiftUI
import WebKit
import XCTest
@testable import FusionMac

@MainActor final class RetainedBrowserPanelTests: XCTestCase {

    func testRetainedBrowserPaneMountsWKWebViewAndPreservesIdentityAcrossWorkspaceChanges() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID

        // Verify PaneScrollContainer creates production WKWebView without prior manual session lookup
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)

        let browserHost = try XCTUnwrap(container.paneHost(for: browserID))
        let webView = try XCTUnwrap(descendants(browserHost).compactMap { $0 as? WKWebView }.first)
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))
        XCTAssertTrue(session.webView === webView, "Production pane host must contain the exact retained session webView")

        // Add Code tab
        workspace.add(.code)
        workspace.selectWorkTab(id: browserID)
        container.configure(workspace: workspace)
        try await settle(container)

        // Verify identity across resize
        for width in [1000, 600, 800] {
            window.setContentSize(NSSize(width: width, height: 650))
            container.configure(workspace: workspace)
            try await settle(container)
            XCTAssertTrue(container.paneHost(for: browserID) === browserHost)
            XCTAssertTrue(descendants(browserHost).contains { $0 === webView })
        }

        // Verify panel collapse and reveal
        workspace.setPanelCollapsed(true)
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(browserHost.isHidden)
        XCTAssertTrue(browserHost.window === window)

        workspace.setPanelCollapsed(false)
        workspace.selectWorkTab(id: browserID)
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertFalse(browserHost.isHidden)
        XCTAssertTrue(container.paneHost(for: browserID) === browserHost)

        // Use as primary
        workspace.usePaneAsPrimary(browserID)
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(container.paneHost(for: browserID) === browserHost)
        XCTAssertTrue(descendants(browserHost).contains { $0 === webView })

        // Covering destination and return
        workspace.destination = .memory
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(container.visiblePaneIDs.isEmpty)
        XCTAssertTrue(container.paneHost(for: browserID) === browserHost)

        workspace.destination = .browser
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertTrue(container.paneHost(for: browserID) === browserHost)
        XCTAssertTrue(descendants(browserHost).contains { $0 === webView })

        // Close browser pane cleanly
        workspace.requestClose(browserID)
        if let pending = workspace.pendingChange {
            workspace.confirmPendingChange(id: pending.id)
        }
        container.configure(workspace: workspace)
        try await settle(container)
        XCTAssertNil(container.paneHost(for: browserID), "Pane host must be removed on close")
        XCTAssertNil(workspace.browsers.session(for: browserID), "Session must be retired on close")
        XCTAssertTrue(session.isTornDown, "Session must be torn down")
    }

    func testVisibleBrowserCannotInterceptWorkTabPointerHitTesting() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let codeID = try XCTUnwrap(workspace.layout.workTabs.first(where: { $0.kind == .code })?.id)
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)

        // Browser is the selected, visible work pane. Its retained native view
        // must never sit above the tab bar in AppKit hit testing.
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, browserID)
        let tabBar = container.workPanelTabBar
        let tabPoint = tabBar.convert(NSPoint(x: 32, y: tabBar.bounds.midY), to: container.superview)
        let hit = try XCTUnwrap(container.hitTest(tabPoint))
        let button = try XCTUnwrap(hit as? NSButton)
        XCTAssertTrue(button.isDescendant(of: tabBar),
                      "A native tab button must win hit testing above a visible browser pane")

        button.performClick(nil)
        try await settle(container)
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, codeID,
                       "A physical click on Code must switch away from a visible browser")
    }

    func testWorkTabBarOwnsEveryTabTargetAndTheNewTarget() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        workspace.add(.browser)
        workspace.add(.chat)
        let expectedTabs = workspace.layout.workTabs
        XCTAssertGreaterThanOrEqual(expectedTabs.count, 3)

        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(container)

        let tabBar = container.workPanelTabBar
        for pane in expectedTabs {
            let frame = try XCTUnwrap(tabBar.tabFrame(for: pane.id))
            // These are deliberately non-text points: near both edges and in
            // open padding between the centered title and embedded close control.
            let points = [
                NSPoint(x: frame.minX + 4, y: frame.midY),
                NSPoint(x: frame.midX, y: frame.midY),
                NSPoint(x: frame.maxX - 42, y: frame.midY),
            ]
            for point in points {
                let parentPoint = tabBar.convert(point, to: container.superview)
                let hit = try XCTUnwrap(container.hitTest(parentPoint))
                let button = try XCTUnwrap(hit as? NSButton)
                XCTAssertTrue(button.isDescendant(of: tabBar),
                              "Every visible tab-body point must hit its native button")
                button.performClick(nil)
                try await settle(container)
                XCTAssertEqual(workspace.layout.workPanel.selectedTabID, pane.id,
                               "A physical click anywhere in the visible tab body must select that tab")
            }
        }

        let newFrame = tabBar.newButtonFrame
        for newPoint in [
            NSPoint(x: newFrame.minX + 4, y: newFrame.midY),
            NSPoint(x: newFrame.midX, y: newFrame.midY),
            NSPoint(x: newFrame.maxX - 4, y: newFrame.midY),
        ] {
            let hit = try XCTUnwrap(container.hitTest(tabBar.convert(newPoint, to: container.superview)))
            let button = try XCTUnwrap(hit as? NSButton)
            XCTAssertTrue(button.isDescendant(of: tabBar),
                          "Every New-surface point must hit the native New button")
            XCTAssertEqual(button.accessibilityLabel(), "New tab")
            XCTAssertEqual(button.bounds.width, 30, accuracy: 0.5)
            button.performClick(nil)
            try await settle(container)
            XCTAssertTrue(tabBar.showsNewTab)
            XCTAssertTrue(container.isNewTabPageVisible)
        }
        XCTAssertTrue(tabBar.showsNewTab, "Every physical click in the New surface must open the page")
    }

    func testNativeWorkTabSwitchesFromFullTitleToIconWithItsNameIntact() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        workspace.add(.terminal)
        workspace.add(.browser)
        let selected = try XCTUnwrap(workspace.layout.workTabs.last)
        let tabBar = NativeWorkPanelTabBar(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 40),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tabBar
        window.orderBack(nil)
        defer { window.close(); _ = workspace.finishNativeClose() }

        func selectedButton() throws -> NSButton {
            let frame = try XCTUnwrap(tabBar.tabFrame(for: selected.id))
            return try XCTUnwrap(tabBar.hitTest(NSPoint(x: frame.minX + 5, y: frame.midY)) as? NSButton)
        }
        try await settle(tabBar)
        let full = try selectedButton()
        let label = try XCTUnwrap(full.accessibilityLabel())
        let hint = try XCTUnwrap(full.toolTip)
        XCTAssertEqual(full.imagePosition, .imageLeading)

        window.setContentSize(NSSize(width: 224, height: 40))
        try await settle(tabBar)
        let compact = try selectedButton()
        XCTAssertTrue(compact === full, "Resizing must retain the native mouse target")
        XCTAssertEqual(compact.imagePosition, .imageOnly)
        XCTAssertEqual(compact.accessibilityLabel(), label)
        XCTAssertEqual(compact.toolTip, hint)
        XCTAssertNotNil(compact.image)
        XCTAssertNotNil(tabBar.overflowButtonFrame)
    }

    func testNarrowWorkTabsKeepSelectionVisibleAndExposeEveryHiddenPane() async throws {
        for tabCount in [3, 4] {
            for width in [CGFloat(280), 360, 418] {
                try await verifyNarrowWorkTabs(count: tabCount, width: width)
            }
        }
    }

    private func verifyNarrowWorkTabs(count: Int, width: CGFloat) async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        for kind in Array([PaneKind.terminal, .chat, .code].prefix(count - 1)) {
            workspace.add(kind)
        }
        let tabs = workspace.layout.workTabs
        XCTAssertEqual(tabs.count, count)
        let selectedID = try XCTUnwrap(workspace.layout.workPanel.selectedTabID)
        let tabBar = NativeWorkPanelTabBar(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 36),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = tabBar
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        try await settle(tabBar)

        let visible = tabs.compactMap { tabBar.tabFrame(for: $0.id) }
        XCTAssertEqual(visible.count + tabBar.hiddenTabIDs.count, count)
        XCTAssertNotNil(tabBar.tabFrame(for: selectedID), "The selected work tab must remain visible at \(width) pt")
        let expectedVisible = width == 280 ? 1 : (width == 418 && count == 3 ? 3 : 2)
        XCTAssertEqual(visible.count, expectedVisible)
        XCTAssertTrue(visible.allSatisfy { $0.width >= 88 }, "Visible tab bodies need a usable native target")
        XCTAssertEqual(tabBar.overflowButtonFrame != nil, count > expectedVisible)
        let newFrame = tabBar.newButtonFrame
        let newButton = try XCTUnwrap(tabBar.hitTest(NSPoint(x: newFrame.midX, y: newFrame.midY)) as? NSButton)
        XCTAssertEqual(newButton.accessibilityLabel(), "New tab")
        XCTAssertEqual(newButton.bounds.width, 30, accuracy: 0.5)

        if width == 280, count == 4,
           let path = ProcessInfo.processInfo.environment["FUSION_DESIGN_CAPTURES"] {
            let root = URL(fileURLWithPath: path).standardizedFileURL
            guard DisposableTestRoot.isCapturePath(root.path, prefix: "fusion-design-system-") else {
                throw XCTSkip("Captures require a dedicated disposable fusion-design-system directory")
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let image = try XCTUnwrap(tabBar.bitmapImageRepForCachingDisplay(in: tabBar.bounds))
            tabBar.cacheDisplay(in: tabBar.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: root.appendingPathComponent("work-tabs-four-280-dark.png"))
        }

        // The hidden menu is prepared after native tracking, as with New.
        if !tabBar.hiddenTabIDs.isEmpty {
            var presentedMenu: NSMenu?
            tabBar.testingOverflowMenuPresenter = { presentedMenu = $0 }
            let overflowFrame = try XCTUnwrap(tabBar.overflowButtonFrame)
            let overflow = try XCTUnwrap(tabBar.hitTest(NSPoint(x: overflowFrame.midX, y: overflowFrame.midY)) as? NSButton)
            XCTAssertEqual(overflow.title, "")
            XCTAssertEqual(overflow.accessibilityLabel(), "More work tabs")
            overflow.performClick(nil)
            XCTAssertNil(presentedMenu)
            try await settle(tabBar)
            let items = try XCTUnwrap(presentedMenu?.items)
            XCTAssertEqual(items.compactMap { ($0.representedObject as? String).flatMap { UUID(uuidString: $0) } },
                           tabBar.hiddenTabIDs)
            for item in items {
                let id = try XCTUnwrap((item.representedObject as? String).flatMap { UUID(uuidString: $0) })
                let pane = try XCTUnwrap(tabs.first { $0.id == id })
                XCTAssertEqual(item.title, workspace.label(for: pane), "Overflow must expose the full pane label")
                XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
                tabBar.update(workspace: workspace)
                try await settle(tabBar)
                XCTAssertEqual(workspace.layout.workPanel.selectedTabID, id)
                XCTAssertNotNil(tabBar.tabFrame(for: id), "Choosing a hidden pane must reveal its selected tab")
            }
        }

        if width > 280, let other = tabs.first(where: { $0.id != workspace.layout.workPanel.selectedTabID && tabBar.tabFrame(for: $0.id) != nil }) {
            let frame = try XCTUnwrap(tabBar.tabFrame(for: other.id))
            let body = try XCTUnwrap(tabBar.hitTest(NSPoint(x: frame.midX, y: frame.midY)) as? NSButton)
            let before = workspace.layout.workTabs.count
            body.performClick(nil)
            tabBar.update(workspace: workspace)
            try await settle(tabBar)
            XCTAssertEqual(workspace.layout.workPanel.selectedTabID, other.id,
                           "The midpoint must select a tab, not hit its close button")
            XCTAssertEqual(workspace.layout.workTabs.count, before)
        }
    }

    func testWorkTabEventMonitorCompletesTabAndNewGesturesOnMouseUp() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let codeID = try XCTUnwrap(workspace.layout.workTabs.first(where: { $0.kind == .code })?.id)
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 650),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        container.configure(workspace: workspace, preferredWidth: 560)
        try await settle(container)

        let tabBar = container.workPanelTabBar
        func event(_ type: NSEvent.EventType, _ localPoint: NSPoint) throws -> NSEvent {
            let windowPoint = tabBar.convert(localPoint, to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: windowPoint,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ))
        }

        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, browserID)
        let codeFrame = try XCTUnwrap(tabBar.tabFrame(for: codeID))
        let codePoint = NSPoint(x: codeFrame.minX + 5, y: codeFrame.midY)
        XCTAssertNil(tabBar.handlePointerEvent(try event(.leftMouseDown, codePoint)))
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, browserID,
                       "Mouse-down alone must not switch tabs")
        XCTAssertNil(tabBar.handlePointerEvent(try event(.leftMouseUp, codePoint)))
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, codeID,
                       "Mouse-up on the same tab must dispatch exactly one selection")

        let newPoint = NSPoint(x: tabBar.newButtonFrame.midX, y: tabBar.newButtonFrame.midY)
        XCTAssertNil(tabBar.handlePointerEvent(try event(.leftMouseDown, newPoint)))
        XCTAssertFalse(tabBar.showsNewTab, "Mouse-down alone must not open a page")
        XCTAssertNil(tabBar.handlePointerEvent(try event(.leftMouseUp, newPoint)))
        XCTAssertTrue(tabBar.showsNewTab, "Mouse-up must open the new-tab page once")
        try await settle(container)
        XCTAssertTrue(container.isNewTabPageVisible)

        let browserFrame = try XCTUnwrap(tabBar.tabFrame(for: browserID))
        let browserPoint = NSPoint(x: browserFrame.midX, y: browserFrame.midY)
        XCTAssertNil(tabBar.handlePointerEvent(try event(.leftMouseDown, browserPoint)))
        XCTAssertNil(tabBar.handlePointerEvent(try event(.leftMouseUp, newPoint)))
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, codeID,
                       "A release over a different control must not switch tabs")
        try await settle(container)
        XCTAssertTrue(tabBar.showsNewTab,
                      "A release over New after pressing another control must leave the page state unchanged")

        XCTAssertNil(tabBar.handlePointerEvent(try event(.leftMouseDown, codePoint)))
        let outsidePoint = NSPoint(x: codePoint.x, y: tabBar.bounds.maxY + 20)
        XCTAssertNil(tabBar.handlePointerEvent(try event(.leftMouseUp, outsidePoint)))
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, codeID,
                       "Releasing outside the pressed control must cancel without a second action")

        let foreignWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        foreignWindow.isReleasedWhenClosed = false
        foreignWindow.makeKeyAndOrderFront(nil)
        defer { foreignWindow.orderOut(nil) }
        let foreignEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: foreignWindow.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        ))
        XCTAssertTrue(tabBar.handlePointerEvent(foreignEvent) === foreignEvent,
                      "A different window's click must pass through untouched")
    }

    func testLayoutPresetReplacementRetiresRemovedBrowserPanes() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))

        workspace.requestPreset(.code)
        if let pending = workspace.pendingChange {
            workspace.confirmPendingChange(id: pending.id)
        }

        XCTAssertNil(workspace.browsers.session(for: browserID), "Browser session must be retired when removed by preset")
        XCTAssertTrue(session.isTornDown, "Removed session must be torn down")
    }

    func testFinishNativeCloseSynchronouslyRetiresBrowserStoreAndClearsDelegates() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.add(.browser)
        let browserID = workspace.layout.focusedPaneID
        let session = try XCTUnwrap(workspace.browsers.session(for: browserID))
        XCTAssertNotNil(session.webView.navigationDelegate)
        XCTAssertNotNil(session.webView.uiDelegate)
        XCTAssertFalse(workspace.browsers.isRetired)
        XCTAssertFalse(session.isTornDown)

        // Call finishNativeClose synchronously
        _ = workspace.finishNativeClose()

        // Immediate synchronous assertions - no await needed
        XCTAssertTrue(workspace.browsers.isRetired, "Browsers store must be marked retired immediately")
        XCTAssertTrue(workspace.browsers.sessions.isEmpty, "All browser sessions must be emptied immediately")
        XCTAssertNil(workspace.browsers.session(for: browserID), "Lookup must return nil immediately")
        XCTAssertNil(workspace.browsers.ensureSession(for: browserID), "Cannot create sessions after retirement")
        XCTAssertTrue(session.isTornDown, "Session must be torn down immediately")
        XCTAssertNil(session.webView.navigationDelegate, "Navigation delegate must be nilled immediately")
        XCTAssertNil(session.webView.uiDelegate, "UI delegate must be nilled immediately")

        // Late callbacks must be rejected and not repopulate state
        var called = false
        session.handleJavaScriptAlert(message: "late") {
            called = true
        }
        XCTAssertTrue(called, "Completion must be called exactly once even after retirement")
        XCTAssertNil(workspace.browsers.session(for: browserID))
    }

    func testLocalPreviewSecurityAndDelegatePolicies() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }

        // 1. Media capture denied
        var mediaDecision: WKPermissionDecision?
        session.handleMediaCapturePermission { decision in
            mediaDecision = decision
        }
        XCTAssertEqual(mediaDecision, .deny)
        XCTAssertNotNil(session.navigationIssue)

        // 2. Open panel cancelled
        var openPanelResult: [URL]? = [URL(fileURLWithPath: "/etc/passwd")]
        session.handleOpenPanel { urls in
            openPanelResult = urls
        }
        XCTAssertNil(openPanelResult)
        XCTAssertNotNil(session.navigationIssue)

        // 3. Auth challenges: server-trust allows default handling, others cancel
        var serverTrustDisposition: URLSession.AuthChallengeDisposition?
        session.handleAuthChallenge(method: NSURLAuthenticationMethodServerTrust as String) { disp, cred in
            serverTrustDisposition = disp
            XCTAssertNil(cred)
        }
        XCTAssertEqual(serverTrustDisposition, .performDefaultHandling)

        var basicDisposition: URLSession.AuthChallengeDisposition?
        session.handleAuthChallenge(method: NSURLAuthenticationMethodHTTPBasic as String) { disp, cred in
            basicDisposition = disp
            XCTAssertNil(cred)
        }
        XCTAssertEqual(basicDisposition, .cancelAuthenticationChallenge)
        XCTAssertNotNil(session.navigationIssue)

        // 4. Without an attached window, page dialogs fail closed and complete exactly once.
        var alertCount = 0
        session.handleJavaScriptAlert(message: "test alert") { alertCount += 1 }
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(session.navigationIssue?.contains("test alert") == true)

        var confirmResult: Bool?
        session.handleJavaScriptConfirm(message: "test confirm") { res in confirmResult = res }
        XCTAssertEqual(confirmResult, false)
        XCTAssertTrue(session.navigationIssue?.contains("test confirm") == true)

        var promptResult: String? = "initial"
        session.handleJavaScriptPrompt(prompt: "test prompt") { res in promptResult = res }
        XCTAssertNil(promptResult)
        XCTAssertTrue(session.navigationIssue?.contains("test prompt") == true)

        // 5. Response policy: loopback and HTTPS redirects allowed; attachments become downloads.
        let loopbackResp = session.decidePolicyFor(response: URL(string: "http://localhost:3000/app"), isMainFrame: true, canShowMIMEType: true, contentDisposition: nil)
        XCTAssertEqual(loopbackResp.policy, .allow)
        XCTAssertNil(loopbackResp.issue)

        let redirectResp = session.decidePolicyFor(response: URL(string: "https://external.example.com/login"), isMainFrame: true, canShowMIMEType: true, contentDisposition: nil)
        XCTAssertEqual(redirectResp.policy, .allow)
        XCTAssertNil(redirectResp.issue)

        let attachmentResp = session.decidePolicyFor(response: URL(string: "http://localhost:3000/report.pdf"), isMainFrame: true, canShowMIMEType: true, contentDisposition: "attachment; filename=\"report.pdf\"")
        XCTAssertEqual(attachmentResp.policy, .download)
        XCTAssertNil(attachmentResp.issue)

        // 5a. Subframe response policy: missing URL, file://, custom scheme, and credentials blocked; ordinary HTTPS subframe allowed
        let missingURLSubframeResp = session.decidePolicyFor(response: nil, isMainFrame: false, canShowMIMEType: true, contentDisposition: nil)
        XCTAssertEqual(missingURLSubframeResp.policy, .cancel)
        XCTAssertNotNil(missingURLSubframeResp.issue)

        let fileSubframeResp = session.decidePolicyFor(response: URL(string: "file:///etc/passwd"), isMainFrame: false, canShowMIMEType: true, contentDisposition: nil)
        XCTAssertEqual(fileSubframeResp.policy, .cancel)
        XCTAssertNotNil(fileSubframeResp.issue)

        let customSchemeSubframeResp = session.decidePolicyFor(response: URL(string: "custom-scheme://host/path"), isMainFrame: false, canShowMIMEType: true, contentDisposition: nil)
        XCTAssertEqual(customSchemeSubframeResp.policy, .cancel)
        XCTAssertNotNil(customSchemeSubframeResp.issue)

        let credSubframeResp = session.decidePolicyFor(response: URL(string: "https://user:password@example.com/frame"), isMainFrame: false, canShowMIMEType: true, contentDisposition: nil)
        XCTAssertEqual(credSubframeResp.policy, .cancel)
        XCTAssertNotNil(credSubframeResp.issue)

        let allowedRemoteSubframeResp = session.decidePolicyFor(response: URL(string: "https://cdn.example.com/embed.html"), isMainFrame: false, canShowMIMEType: true, contentDisposition: nil)
        XCTAssertEqual(allowedRemoteSubframeResp.policy, .allow)
        XCTAssertNil(allowedRemoteSubframeResp.issue)

        // 5b. Content-Disposition case insensitivity via HTTPURLResponse
        let mixedCaseResp = HTTPURLResponse(
            url: URL(string: "http://localhost:3000/download")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["cOnTeNt-dIsPoSiTiOn": "attachment; filename=\"data.csv\""]
        )
        let extractedDisposition = mixedCaseResp?.value(forHTTPHeaderField: "Content-Disposition")
        XCTAssertNotNil(extractedDisposition)
        let caseInsensitiveAttachmentResp = session.decidePolicyFor(
            response: URL(string: "http://localhost:3000/download"),
            isMainFrame: true,
            canShowMIMEType: true,
            contentDisposition: extractedDisposition
        )
        XCTAssertEqual(caseInsensitiveAttachmentResp.policy, .download)
        XCTAssertNil(caseInsensitiveAttachmentResp.issue)

        // 6. Valid new-tab and download URLs proceed to their native user review delegates.
        let loopbackAction = session.decidePolicyFor(action: URL(string: "http://localhost:3000/home"), isMainFrame: true, isDownload: false, hasTargetFrame: true)
        XCTAssertEqual(loopbackAction.policy, .allow)

        let externalAction = session.decidePolicyFor(action: URL(string: "http://google.com"), isMainFrame: true, isDownload: false, hasTargetFrame: true)
        XCTAssertEqual(externalAction.policy, .allow)

        let blankAction = session.decidePolicyFor(action: URL(string: "about:blank"), isMainFrame: true, isDownload: false, hasTargetFrame: true)
        XCTAssertEqual(blankAction.policy, .cancel)

        let popupAction = session.decidePolicyFor(action: URL(string: "http://localhost:3000/popup"), isMainFrame: false, isDownload: false, hasTargetFrame: false)
        XCTAssertEqual(popupAction.policy, .allow)

        let downloadAction = session.decidePolicyFor(action: URL(string: "http://localhost:3000/file.zip"), isMainFrame: true, isDownload: true, hasTargetFrame: true)
        XCTAssertEqual(downloadAction.policy, .download)

        // 7. Post-teardown late callbacks: safe completion with cancel/deny/nil
        session.tearDown()
        XCTAssertTrue(session.isTornDown)

        var lateAlertCount = 0
        session.handleJavaScriptAlert(message: "late") { lateAlertCount += 1 }
        XCTAssertEqual(lateAlertCount, 1)

        var lateMediaDecision: WKPermissionDecision?
        session.handleMediaCapturePermission { decision in lateMediaDecision = decision }
        XCTAssertEqual(lateMediaDecision, .deny)

        var lateAuthDisposition: URLSession.AuthChallengeDisposition?
        session.handleAuthChallenge(method: NSURLAuthenticationMethodServerTrust as String) { disp, _ in lateAuthDisposition = disp }
        XCTAssertEqual(lateAuthDisposition, .cancelAuthenticationChallenge)
    }

    private func settle(_ view: NSView) async throws {
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        view.layoutSubtreeIfNeeded()
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}
