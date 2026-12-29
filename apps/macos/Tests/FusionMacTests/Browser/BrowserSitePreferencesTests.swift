import Foundation
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class BrowserSitePreferencesTests: XCTestCase {
    func testSiteDecisionsAreExactOriginAndProfileScopedAndSurviveRestart() throws {
        let suite = "BrowserSitePreferencesTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = BrowserSitePreferences(defaults: defaults)
        XCTAssertNil(settings.decision(for: "https://example.com", kind: .camera, profileID: "first"))
        settings.setDecision(.allow, for: "https://example.com", kind: .camera, profileID: "first")
        settings.setDecision(.deny, for: "https://example.com", kind: .microphone, profileID: "first")
        let restored = BrowserSitePreferences(defaults: defaults)
        XCTAssertEqual(restored.decision(for: "https://example.com", kind: .camera, profileID: "first"), .allow)
        XCTAssertEqual(restored.decision(for: "https://example.com", kind: .microphone, profileID: "first"), .deny)
        XCTAssertNil(restored.decision(for: "https://sub.example.com", kind: .camera, profileID: "first"))
        XCTAssertNil(restored.decision(for: "http://example.com", kind: .camera, profileID: "first"))
        XCTAssertNil(restored.decision(for: "https://example.com:8443", kind: .camera, profileID: "first"))
        XCTAssertNil(restored.decision(for: "https://example.com", kind: .camera, profileID: "second"))
        restored.reset(origin: "https://example.com", profileID: "first")
        XCTAssertNil(BrowserSitePreferences(defaults: defaults).decision(for: "https://example.com", kind: .camera, profileID: "first"))
    }

    func testEverySiteCapabilityCanBeAllowedDeniedAndReset() throws {
        let suite = "BrowserSitePreferencesTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = BrowserSitePreferences(defaults: defaults)
        let origin = "http://localhost:49152"
        for kind in BrowserPermissionKind.allCases {
            XCTAssertNil(settings.decision(for: origin, kind: kind, profileID: "default"))
            settings.setDecision(.allow, for: origin, kind: kind, profileID: "default")
            XCTAssertEqual(settings.decision(for: origin, kind: kind, profileID: "default"), .allow)
            settings.setDecision(.deny, for: origin, kind: kind, profileID: "default")
            XCTAssertEqual(settings.decision(for: origin, kind: kind, profileID: "default"), .deny)
        }
        XCTAssertEqual(settings.savedOrigins(for: "default"), [origin])
        settings.reset(origin: origin, profileID: "default")
        XCTAssertTrue(settings.savedOrigins(for: "default").isEmpty)
        for kind in BrowserPermissionKind.allCases {
            XCTAssertNil(BrowserSitePreferences(defaults: defaults).decision(for: origin, kind: kind, profileID: "default"))
        }
    }

    func testAgentTabUsesFreshCookiesAndDoesNotInheritOrSaveProfilePermissions() throws {
        let suite = "BrowserSitePreferencesTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = BrowserSitePreferences(defaults: defaults)
        settings.setDataMode(.persistent, for: "owner")
        let origin = "https://example.invalid"
        for kind in BrowserPermissionKind.allCases {
            settings.setDecision(.allow, for: origin, kind: kind, profileID: "owner")
        }
        let tab = LocalPreviewSession(paneID: UUID(), profileID: "owner", sitePreferences: settings, isAgentOwned: true)
        let another = LocalPreviewSession(paneID: UUID(), profileID: "owner", sitePreferences: settings, isAgentOwned: true)
        defer { tab.tearDown(); another.tearDown() }
        XCTAssertFalse(tab.webView.configuration.websiteDataStore.isPersistent)
        for kind in BrowserPermissionKind.allCases {
            XCTAssertNil(tab.permission(for: origin, kind: kind))
            tab.rememberPermission(.deny, for: origin, kind: kind)
            XCTAssertEqual(tab.permission(for: origin, kind: kind), .deny)
            XCTAssertNil(another.permission(for: origin, kind: kind))
            XCTAssertEqual(settings.decision(for: origin, kind: kind, profileID: "owner"), .allow)
        }
    }

    func testProfileChoicePersistsAndControlsNewWebViewDataStore() throws {
        let suite = "BrowserSitePreferencesTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = BrowserSitePreferences(defaults: defaults)
        XCTAssertEqual(settings.dataMode(for: "first"), .private)
        settings.setDataMode(.persistent, for: "first")
        let restored = BrowserSitePreferences(defaults: defaults)
        XCTAssertEqual(restored.dataMode(for: "first"), .persistent)
        XCTAssertEqual(restored.dataMode(for: "second"), .private)
        let persistent = LocalPreviewSession(paneID: UUID(), profileID: "first", sitePreferences: restored)
        let privateSession = LocalPreviewSession(paneID: UUID(), profileID: "second", sitePreferences: restored)
        defer { persistent.tearDown(); privateSession.tearDown() }
        XCTAssertTrue(persistent.webView.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(privateSession.webView.configuration.websiteDataStore.isPersistent)
        XCTAssertNil(persistent.browserAuthority.grant, "A saved profile must not restore agent access")
    }

    func testActiveAgentCannotDeliverPageNotificationUntilUserTakesControl() throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        XCTAssertTrue(session.canDeliverSiteNotification)
        session.browserAuthority.documentSettled(at: URL(string: "https://example.com")!)
        _ = try session.browserAuthority.allowCurrentSite()
        _ = try session.browserAuthority.beginRun()
        XCTAssertFalse(session.canDeliverSiteNotification)
        session.noteBrowserNeedsUser()
        XCTAssertTrue(session.browserAuthority.isUserInControl)
        XCTAssertFalse(session.canDeliverSiteNotification, "Automatic pause is not human consent")
        session.takeOverBrowser()
        XCTAssertTrue(session.canDeliverSiteNotification)
        session.handBackBrowser()
        XCTAssertFalse(session.canDeliverSiteNotification)
    }

    func testCrashRecoveryIsBoundedAndRevokesOldDocument() async throws {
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
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.navigate(to: page.absoluteString)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.webView.url != page || session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= deadline { return XCTFail("Crash fixture did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        let grant = try session.allowBrowserAgentOnCurrentSite()
        let run = try session.browserAuthority.beginRun()
        let beforeWake = session.browserAuthority.documentID
        session.browserDidWake()
        XCTAssertNil(session.browserAuthority.documentID, "Wake must retire the old document before an async readiness check")
        let wakeDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.browserAuthority.documentID == nil {
            if ContinuousClock.now >= wakeDeadline { return XCTFail("Wake did not settle") }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotEqual(session.browserAuthority.documentID, beforeWake)
        XCTAssertEqual(session.browserAuthority.grant, grant)
        XCTAssertEqual(session.browserAuthority.run, run)
        let oldDocument = session.browserAuthority.documentID
        var reloads: [URL] = []
        session.performAgentReload = { url in reloads.append(url); return nil }
        session.webViewWebContentProcessDidTerminate(session.webView)
        XCTAssertNil(session.browserAuthority.documentID)
        XCTAssertNotEqual(session.browserAuthority.documentID, oldDocument)
        XCTAssertEqual(session.browserAuthority.grant, grant)
        XCTAssertEqual(session.browserAuthority.run, run)
        XCTAssertEqual(reloads, [page])
        session.webViewWebContentProcessDidTerminate(session.webView)
        XCTAssertEqual(reloads, [page], "A repeated crash must not loop forever")

        session.browserAuthority.documentSettled(at: page)
        var delayedReady: ((Bool) -> Void)?
        session.performWakeReadyCheck = { delayedReady = $0 }
        session.browserDidWake()
        XCTAssertNil(session.browserAuthority.documentID)
        session.invalidateBrowserDocument(to: page)
        delayedReady?(true)
        XCTAssertNil(session.browserAuthority.documentID, "A callback from an older wake must not settle a newer document")

        session.browserAuthority.documentSettled(at: page)
        session.wakeReadyTimeout = .milliseconds(20)
        session.performWakeReadyCheck = { _ in }
        session.browserDidWake()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(session.browserAuthority.documentID)
        XCTAssertEqual(session.navigationIssue, "The browser page did not resume after wake. Reload to continue.")
    }
}
