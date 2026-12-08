import AppKit
import Foundation
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class BrowserUserPolicyTests: XCTestCase {
    @available(macOS 27.0, *)
    func testGeolocationUsesExactPublicWKUIDelegateSelector() {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let selector = #selector(WKUIDelegate.webView(_:requestGeolocationPermissionFor:initiatedByFrame:decisionHandler:))
        XCTAssertTrue(session.responds(to: selector), "Location requests must reach native session mediation")
    }
    func testNativeDecisionAlertsDefaultToDenyAndCancel() {
        for (allow, deny) in [("Allow", "Deny"), ("Open Tab", "Cancel"),
                              ("Allow", "Cancel"), ("Replace", "Cancel")] {
            let alert = NSAlert()
            BrowserDecisionAlert.configure(alert, allow: allow, deny: deny)
            XCTAssertEqual(alert.buttons.map(\.title), [allow, deny])
            XCTAssertTrue(alert.window.defaultButtonCell === alert.buttons[1].cell,
                          "Return must choose the deny/cancel button")
            XCTAssertEqual(alert.buttons[1].keyEquivalent, "\r")
            XCTAssertTrue(BrowserDecisionAlert.shouldDenyEscape(keyCode: 53,
                eventWindow: alert.window, sheet: alert.window))
            XCTAssertFalse(BrowserDecisionAlert.shouldDenyEscape(keyCode: 53,
                eventWindow: NSWindow(), sheet: alert.window))
        }
    }

    func testDetachedWebKitJavaScriptConfirmDeniesThroughUIDelegate() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let page = URL(string: "https://example.com/permission-fixture")!
        session.webView.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        session.webView.loadHTMLString("<html><body>Dialog fixture</body></html>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != page || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline { return XCTFail("Detached browser fixture did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let decision = try await session.webView.evaluateJavaScript("confirm('Proceed?')") as? Bool
        XCTAssertEqual(decision, false)
    }

    func testDetachedWebKitNotificationBridgeExistsAndDefaultsDeny() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let page = URL(string: "https://example.com/notification-fixture")!
        session.webView.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        session.webView.loadHTMLString("<html><body>Notification fixture</body></html>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != page || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline { return XCTFail("Notification fixture did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let api = try await session.webView.evaluateJavaScript("typeof Notification + ':' + typeof Notification.requestPermission") as? String
        XCTAssertEqual(api, "function:function")
        _ = try await session.webView.evaluateJavaScript("window.__notificationDecision='pending'; Notification.requestPermission().then(value => window.__notificationDecision=value); true")
        let decisionDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        var decision = "pending"
        while decision == "pending" && ContinuousClock.now < decisionDeadline {
            try await Task.sleep(for: .milliseconds(20))
            decision = try await session.webView.evaluateJavaScript("window.__notificationDecision") as? String ?? "pending"
        }
        XCTAssertEqual(decision, "denied")
    }

    func testNotificationShimInstallsWhenWebKitHasNoOriginalNotificationAPI() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
#if DEBUG
        NativeTestWebKitNetwork.configure(configuration)
#endif
        configuration.userContentController.addUserScript(WKUserScript(source:
            "Object.defineProperty(window,'Notification',{value:undefined,configurable:true}); window.__originalNotificationHidden=true;",
            injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        let bridge = BrowserNotificationBridge(session: session)
        bridge.install(on: configuration.userContentController)
        defer { bridge.remove(from: configuration.userContentController) }
        let pageView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), configuration: configuration)
        pageView.loadHTMLString("<html><body>Notification fallback fixture</body></html>",
                                baseURL: URL(string: "https://example.com/notification-fallback")!)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while pageView.isLoading || pageView.url == nil {
            if ContinuousClock.now >= deadline { return XCTFail("Notification fallback fixture did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let originalHidden = try await pageView.evaluateJavaScript("window.__originalNotificationHidden") as? Bool
        let notificationType = try await pageView.evaluateJavaScript("typeof Notification") as? String
        XCTAssertEqual(originalHidden, true)
        XCTAssertEqual(notificationType, "function", "Native bridge must install without a WebKit Notification global")
        guard notificationType == "function" else { return }
        let api = try await pageView.evaluateJavaScript("typeof Notification + ':' + typeof Notification.requestPermission") as? String
        XCTAssertEqual(api, "function:function")
        _ = try await pageView.evaluateJavaScript("window.__notificationDecision='pending'; Notification.requestPermission().then(value=>window.__notificationDecision=value); true")
        let decisionDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        var decision = "pending"
        while decision == "pending" && ContinuousClock.now < decisionDeadline {
            try await Task.sleep(for: .milliseconds(20))
            decision = try await pageView.evaluateJavaScript("window.__notificationDecision") as? String ?? "pending"
        }
        XCTAssertEqual(decision, "denied")
    }
    func testDownloadPolicyAdmitsOnlyValidHTTPSourceAndAttachment() {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let publicURL = URL(string: "https://example.com/report.pdf")!
        XCTAssertEqual(session.decidePolicyFor(action: publicURL, isMainFrame: true,
            isDownload: true, hasTargetFrame: true).policy, .download)
        XCTAssertEqual(session.decidePolicyFor(response: publicURL, isMainFrame: true,
            canShowMIMEType: true, contentDisposition: "attachment; filename=report.pdf").policy, .download)
        XCTAssertEqual(session.decidePolicyFor(action: URL(fileURLWithPath: "/tmp/private"), isMainFrame: true,
            isDownload: true, hasTargetFrame: true).policy, .cancel)
        XCTAssertEqual(session.decidePolicyFor(response: URL(fileURLWithPath: "/tmp/private"), isMainFrame: true,
            canShowMIMEType: false, contentDisposition: nil).policy, .cancel)
    }

    func testPopupRequestOnlyAdmitsValidatedURLForUserPrompt() {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        let url = URL(string: "https://example.com/second")!
        XCTAssertEqual(session.decidePolicyFor(action: url, isMainFrame: true,
            isDownload: false, hasTargetFrame: false).policy, .allow)
        XCTAssertEqual(session.decidePolicyFor(action: URL(fileURLWithPath: "/tmp/private"), isMainFrame: true,
            isDownload: false, hasTargetFrame: false).policy, .cancel)
        XCTAssertNil(session.onOpenNewTab)
    }
}
