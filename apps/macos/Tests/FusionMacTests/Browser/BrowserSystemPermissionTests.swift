import AppKit
import CoreLocation
import Foundation
import UserNotifications
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class BrowserSystemPermissionTests: XCTestCase {
    func testNotificationAllowWithoutMacAuthorizationKeepsAllowAndShowsSettingsNote() async throws {
        try await withPage(kind: .notifications) { session, origin in
            session.sitePreferences.reset(origin: origin, profileID: session.profileID)
            for status: UNAuthorizationStatus in [.notDetermined, .denied] {
                session.notificationAuthorizationStatus = { status }
                _ = try await session.webView.evaluateJavaScript("window.__permissionResult='pending'; Notification.requestPermission().then(value => window.__permissionResult=value); true")
                if status == .notDetermined {
                    let window = try XCTUnwrap(session.webView.window)
                    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                    while window.attachedSheet == nil && ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    let sheet = try XCTUnwrap(window.attachedSheet)
                    window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
                }
                let value = try await self.result(in: session, deadline: .seconds(1))
                XCTAssertEqual(value, "denied")
                XCTAssertEqual(session.sitePreferences.decision(for: origin, kind: .notifications,
                                                               profileID: session.profileID), .allow)
                XCTAssertEqual(session.navigationIssue,
                    "Fusion needs notification permission in System Settings → Notifications")
            }
        }
    }

    func testLocationAllowWithoutMacAuthorizationReturnsErrorOneWithinOneSecond() async throws {
        try await withPage(kind: .location) { session, origin in
            for status: CLAuthorizationStatus in [.notDetermined, .denied, .restricted] {
                session.locationAuthorizationStatus = { status }
                session.locationServicesEnabled = { true }
                _ = try await session.webView.evaluateJavaScript("window.__permissionResult='pending'; window.__permissionStarted=performance.now(); navigator.geolocation.getCurrentPosition(() => window.__permissionResult='success', error => {window.__permissionElapsed=performance.now()-window.__permissionStarted; window.__permissionResult=String(error.code);}, {timeout:10000}); true")
                let deniedResult = try await self.result(in: session, deadline: .seconds(1))
                XCTAssertEqual(deniedResult, "1")
                let elapsed = try await session.webView.evaluateJavaScript("window.__permissionElapsed") as? Double
                XCTAssertLessThan(try XCTUnwrap(elapsed), 1_000)
                XCTAssertEqual(session.sitePreferences.decision(for: origin, kind: .location,
                                                               profileID: session.profileID), .allow)
                XCTAssertEqual(session.navigationIssue,
                    "Fusion needs location permission in System Settings → Privacy & Security → Location Services")
                XCTAssertNil(session.webView.window?.attachedSheet, "Saved Allow must not open another permission prompt")
            }
            _ = try await session.webView.evaluateJavaScript("window.__permissionResult='pending'; navigator.geolocation.watchPosition(() => window.__permissionResult='success', error => window.__permissionResult=String(error.code)); true")
            let watchResult = try await self.result(in: session, deadline: .seconds(1))
            XCTAssertEqual(watchResult, "1")
            _ = try await session.webView.evaluateJavaScript("window.__permissionResult='cancelled'; const id=navigator.geolocation.watchPosition(() => window.__permissionResult='success', () => window.__permissionResult='error'); navigator.geolocation.clearWatch(id); true")
            try await Task.sleep(for: .milliseconds(50))
            let clearedWatch = try await session.webView.evaluateJavaScript("window.__permissionResult") as? String
            XCTAssertEqual(clearedWatch, "cancelled")
            session.locationAuthorizationStatus = { .authorizedAlways }
            session.locationServicesEnabled = { false }
            _ = try await session.webView.evaluateJavaScript("window.__permissionResult='pending'; navigator.geolocation.getCurrentPosition(() => window.__permissionResult='success', error => window.__permissionResult=String(error.code), {timeout:10000}); true")
            let unavailableResult = try await self.result(in: session, deadline: .seconds(1))
            XCTAssertEqual(unavailableResult, "2")
            XCTAssertEqual(session.navigationIssue,
                "Location is unavailable. Check System Settings → Privacy & Security → Location Services")
        }
    }

    private func result(in session: LocalPreviewSession, deadline duration: Duration) async throws -> String {
        let deadline = ContinuousClock.now.advanced(by: duration)
        var result = "pending"
        while result == "pending" && ContinuousClock.now < deadline {
            result = try await session.webView.evaluateJavaScript("window.__permissionResult") as? String ?? "pending"
            if result == "pending" { try await Task.sleep(for: .milliseconds(10)) }
        }
        return result
    }

    private func withPage(kind: BrowserPermissionKind,
                          body: (LocalPreviewSession, String) async throws -> Void) async throws {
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
        let suite = "BrowserSystemPermissionTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = BrowserSitePreferences(defaults: defaults)
        preferences.setDecision(.allow, for: origin, kind: kind, profileID: "fixture")
        let session = LocalPreviewSession(paneID: UUID(), profileID: "fixture", sitePreferences: preferences)
        defer { session.tearDown() }
        session.notificationAuthorizationStatus = { .denied }
        session.locationAuthorizationStatus = { .denied }
        session.locationServicesEnabled = { true }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = session.webView
        defer { window.contentView = nil; window.orderOut(nil) }
        session.navigate(to: page.absoluteString)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != page || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline { XCTFail("Loopback permission fixture did not settle"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await body(session, origin)
    }
}
