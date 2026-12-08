import AppKit
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class BrowserMediaPermissionTests: XCTestCase {
    func testFirstCombinedCameraAndMicrophoneRequestShowsNativeDefaultDeny() async throws {
        try await withMediaFrame { session, window, frame, defaults, origin in
            var decisions: [WKPermissionDecision] = []
            session.webView(session.webView, requestMediaCapturePermissionFor: frame.securityOrigin,
                            initiatedByFrame: frame, type: .cameraAndMicrophone) { decisions.append($0) }
            try await until("combined media permission sheet") { window.attachedSheet != nil }
            let sheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(sheet.defaultButtonCell?.title, "Deny")
            XCTAssertTrue(decisions.isEmpty, "WebKit must wait for the native choice")
            window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            try await until("media denial completion") { decisions.count == 1 }
            XCTAssertEqual(decisions, [.deny])
            try await until("media sheet dismissal") { window.attachedSheet == nil }

            let restored = BrowserSitePreferences(defaults: defaults)
            for kind in [BrowserPermissionKind.camera, .microphone] {
                XCTAssertEqual(restored.decision(for: origin, kind: kind, profileID: "default"), .deny)
            }
        }
    }

    func testRememberedCameraAndMicrophoneDenialsReturnWithoutSheet() async throws {
        try await withMediaFrame(rememberDenials: true) { session, window, frame, _, _ in
            for type in [WKMediaCaptureType.camera, .microphone, .cameraAndMicrophone] {
                var decisions: [WKPermissionDecision] = []
                session.webView(session.webView, requestMediaCapturePermissionFor: frame.securityOrigin,
                                initiatedByFrame: frame, type: type) { decisions.append($0) }
                XCTAssertEqual(decisions, [.deny])
                XCTAssertNil(window.attachedSheet)
            }
        }
    }

    func testPermissionDelegateRefusesMismatchedInitiatingSecurityOrigin() async throws {
        try await withMediaFrame { _, _, otherFrame, _, otherOrigin in
            try await withMediaFrame { session, window, frame, _, origin in
                XCTAssertNotEqual(otherOrigin, origin)
                session.sitePreferences.setDecision(.allow, for: origin, kind: .camera, profileID: "default")
                var decisions: [WKPermissionDecision] = []
                session.webView(session.webView, requestMediaCapturePermissionFor: otherFrame.securityOrigin,
                                initiatedByFrame: frame, type: .camera) { decisions.append($0) }
                XCTAssertEqual(decisions, [.deny])
                XCTAssertNil(window.attachedSheet)
            }
        }
    }

    private func withMediaFrame(
        rememberDenials: Bool = false,
        check: (LocalPreviewSession, NSWindow, WKFrameInfo, UserDefaults, String) async throws -> Void
    ) async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/browser287/server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, "--port", "0"]
        let output = Pipe()
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { server.terminate(); server.waitUntilExit() }
        let address = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let page = try XCTUnwrap(URL(string: address)?.appendingPathComponent("permission"))
        let origin = try XCTUnwrap(NativeBrowserAuthority.origin(of: page))
        let suite = "BrowserMediaPermissionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        if rememberDenials {
            let preferences = BrowserSitePreferences(defaults: defaults)
            preferences.setDecision(.deny, for: origin, kind: .camera, profileID: "default")
            preferences.setDecision(.deny, for: origin, kind: .microphone, profileID: "default")
        }

        let session = LocalPreviewSession(paneID: UUID(), sitePreferences: BrowserSitePreferences(defaults: defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = session.webView
        let frames = MediaFrameCapture()
        session.webView.configuration.userContentController.add(frames, name: "mediaFrame")
        session.webView.configuration.userContentController.addUserScript(WKUserScript(
            source: "webkit.messageHandlers.mediaFrame.postMessage('ready')",
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        defer {
            session.webView.configuration.userContentController.removeScriptMessageHandler(forName: "mediaFrame")
            session.tearDown()
            window.orderOut(nil)
        }

        session.navigate(to: page.absoluteString)
        try await until("real settled frame") {
            frames.frame != nil && session.browserAuthority.documentID != nil &&
                session.webView.url == page && !session.webView.isLoading
        }
        let frame = try XCTUnwrap(frames.frame)
        XCTAssertTrue(frame.isMainFrame)
        XCTAssertTrue(session.webView.uiDelegate === session)
        try await check(session, window, frame, defaults, origin)
    }

    private func until(_ stage: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !ready() {
            if ContinuousClock.now >= deadline { return XCTFail("Timed out waiting for \(stage)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

@MainActor
private final class MediaFrameCapture: NSObject, WKScriptMessageHandler {
    var frame: WKFrameInfo?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        frame = message.frameInfo
    }
}
