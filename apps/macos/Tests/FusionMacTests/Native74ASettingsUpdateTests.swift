import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI
import XCTest
@testable import FusionMac

/// The actual General settings section, hosted with synthetic update state.
@MainActor final class Native74ASettingsUpdateTests: XCTestCase {
    private let restartIdentifier = "fusion.update.settings.restart"

    func testRestartButtonRequiresStageAndUsesControllerRestartPath() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let fixture = try makeFixture()
        var terminationCount = 0
        let updates = fixture.controller(terminate: { terminationCount += 1 })
        let window = try hostSettings(updates: updates, defaults: fixture.defaults)
        defer { window.orderOut(nil); window.close() }

        _ = try await element("Updates", in: window)
        XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title,
            label: restartIdentifier, role: kAXButtonRole), "Unstaged Settings must hide Update")

        updates.stageForTesting(try manifest(version: "0.1.999", build: 999_999), in: fixture.root)
        let restart = try await element(restartIdentifier, role: kAXButtonRole, in: window)
        let labelledRestart = try await element("Update", role: kAXButtonRole, in: window)
        XCTAssertTrue(CFEqual(restart, labelledRestart))
        let check = try await element("Check now", role: kAXButtonRole, in: window)
        let checkPosition = try sidebarCleanupAXPosition(check)
        let updatePosition = try sidebarCleanupAXPosition(restart)
        XCTAssertGreaterThan(updatePosition.x, checkPosition.x, "Update must be to the right of Check now")
        XCTAssertEqual(updatePosition.y, checkPosition.y, accuracy: 6, "Update must share the Check now row")
        XCTAssertTrue(try enabled(restart))
        XCTAssertEqual(AXUIElementPerformAction(restart, kAXPressAction as CFString), .success)
        XCTAssertEqual(terminationCount, 1, "Settings must call the controller's restartToUpdate path")
        XCTAssertTrue(updates.isRestartPending)
        let pendingRestart = try await element(restartIdentifier, role: kAXButtonRole, in: window)
        XCTAssertFalse(try enabled(pendingRestart))
    }

    func testReadySettingsSectionInLightAndDark() async throws {
        let captures = try captureRoot()
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let fixture = try makeFixture()
            let updates = fixture.controller(terminate: { XCTFail("Visual QA must not restart") })
            updates.stageForTesting(try manifest(version: "0.1.999", build: 999_999), in: fixture.root)
            let window = try hostSettings(updates: updates, defaults: fixture.defaults,
                appearance: appearance, height: 850)
            defer { window.orderOut(nil); window.close() }
            _ = try await element("Updates", in: window)
            _ = try await element("Update available: Fusion 0.1.999", in: window)
            let restart = try await element(restartIdentifier, role: kAXButtonRole, in: window)
            let labelledRestart = try await element("Update", role: kAXButtonRole, in: window)
            XCTAssertTrue(CFEqual(restart, labelledRestart))
            XCTAssertTrue(try enabled(restart))
            if let captures {
                let scheme = appearance == .darkAqua ? "dark" : "light"
                try await capture(window, to: captures.appendingPathComponent(
                    "settings-updates-ready-\(scheme)-0.1.png"), revealing: restart)
            }
        }
    }

    func testUpdateProfileInLightAndDark() async throws {
        let captures = try captureRoot()
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let fixture = try makeFixture()
            let dark = appearance == .darkAqua
            var feeds: [NativeUpdateProfile: URL] = [
                .stable: URL(string: "https://stable.example.invalid/manifest.json")!
            ]
            if dark {
                feeds[.beta] = URL(string: "https://beta.example.invalid/manifest.json")
                fixture.defaults.set("beta", forKey: "fusion.native.updates.profile")
            }
            let updates = fixture.controller(profileFeeds: feeds, terminate: { XCTFail("Unexpected restart") })
            let window = try hostSettings(updates: updates, defaults: fixture.defaults,
                appearance: appearance, height: 850)
            defer { window.orderOut(nil); window.close() }
            _ = try await element("fusion.update.settings.installedProfile", in: window)
            let picker = try await element("fusion.update.settings.profile", in: window)
            XCTAssertTrue(try enabled(picker))
            XCTAssertEqual(updates.profile, dark ? .beta : .stable)
            if !dark { _ = try await element("fusion.update.settings.betaUnavailable", in: window) }
            if let captures {
                try await capture(window, to: captures.appendingPathComponent(
                    "settings-update-profile-\(dark ? "dark" : "light").png"), revealing: picker, scale: 1)
            }
        }
    }

    func testRestartButtonDisablesDuringHeldDownload() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let fixture = try makeFixture()
        var terminationCount = 0
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Held74AUpdateURLProtocol.self]
        let updates = fixture.controller(feed: NativeUpdateFeed(configuration: configuration),
            feedURL: URL(string: "https://fusion-update-74a.invalid/manifest"),
            terminate: { terminationCount += 1 })
        updates.stageForTesting(try manifest(version: "0.1.998", build: 999_998), in: fixture.root)
        let window = try hostSettings(updates: updates, defaults: fixture.defaults)
        defer { window.orderOut(nil); window.close() }
        let initialRestart = try await element(restartIdentifier, role: kAXButtonRole, in: window)
        XCTAssertTrue(try enabled(initialRestart))

        let checkStarted = ContinuousClock.now
        let checking = Task { await updates.checkNow() }
        defer { checking.cancel() }
        let deadline = ContinuousClock.now + .seconds(10)
        while updates.availablePresentation == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let availabilityLatency = ContinuousClock.now - checkStarted
        let elapsed = availabilityLatency.components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1_000_000_000_000_000_000
        print("FUSION_74A_SETTINGS_AVAILABLE_SECONDS=\(seconds)")
        while (updates.downloadProgress?.receivedBytes ?? 0) < 65_536 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(Held74AUpdateURLProtocol.downloadStarted, "Synthetic DMG response must remain held")
        XCTAssertEqual(updates.checkProgress?.label, "Downloading update…")
        XCTAssertGreaterThanOrEqual(updates.downloadProgress?.receivedBytes ?? 0, 65_536)
        XCTAssertEqual(updates.downloadProgress?.totalBytes, 131_072)
        XCTAssertEqual(updates.availablePresentation?.title, "Fusion 0.1.999 is available")
        _ = try await element("fusion.update.settings.available", in: window)
        _ = try await element("fusion.update.settings.notes", in: window)
        _ = try await element("fusion.update.settings.progress", in: window)
        let checkingRestart = try await element(restartIdentifier, role: kAXButtonRole, in: window)
        XCTAssertFalse(try enabled(checkingRestart))
        let cancel = try await element("fusion.update.settings.cancel", role: kAXButtonRole, in: window)
        XCTAssertTrue(try enabled(cancel))
        XCTAssertEqual(terminationCount, 0)
        if let captures = try captureRoot() {
            try await capture(window, to: captures.appendingPathComponent(
                "settings-updates-downloading-light-0.1.png"), revealing: cancel)
        }
        XCTAssertEqual(AXUIElementPerformAction(cancel, kAXPressAction as CFString), .success)
        await checking.value
        XCTAssertNil(updates.lastCheck, "Cancel is not a successful update check")
        XCTAssertEqual(updates.readyVersion, "0.1.998", "Cancelled replacement retains the prior verified stage")
        XCTAssertEqual(terminationCount, 0)
        let children = try FileManager.default.contentsOfDirectory(at: fixture.root,
            includingPropertiesForKeys: nil)
        XCTAssertFalse(children.contains { $0.lastPathComponent.hasPrefix("fusion-update-") },
            "The cancelled candidate work directory must be discarded")
    }

    private func makeFixture() throws -> SettingsFixture74A {
        let root = try disposablePath("settings-update")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let app = root.appendingPathComponent("Fusion.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        let script = root.appendingPathComponent("synthetic-updater.sh")
        try "#!/bin/sh\nexit 1\n".write(to: script, atomically: true, encoding: .utf8)
        let name = "FusionSettings74A-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.set(NativeSettingsTab.general.rawValue, forKey: NativeSettingsTab.storageKey)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return SettingsFixture74A(root: root, app: app, script: script, defaults: defaults)
    }

    private func manifest(version: String, build: Int) throws -> NativeUpdateManifest {
        try NativeUpdateFeed.parse(JSONSerialization.data(withJSONObject: [
            "version": version, "build": build,
            "dmg_url": "https://fusion-update-74a.invalid/update.dmg",
            "dmg_sha256": String(repeating: "a", count: 64), "dmg_size": 3,
            "minimum_macos": "14.0", "release_notes": "Synthetic Settings update"
        ]))
    }

    private func hostSettings(updates: NativeUpdateController, defaults: UserDefaults,
                              appearance: NSAppearance.Name = .aqua,
                              height: CGFloat = FusionSettingsView.defaultHeight) throws -> NSWindow {
        let view = FusionSettingsView()
            .environment(updates)
            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
            .environment(\.appearsActive, true)
            .defaultAppStorage(defaults)
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100,
            width: FusionSettingsView.defaultWidth, height: height),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Fusion Settings 74A \(UUID().uuidString)"
        window.appearance = NSAppearance(named: appearance)
        window.contentView = NSHostingView(rootView: view)
        window.makeKeyAndOrderFront(nil)
        let application = AXUIElementCreateApplication(getpid())
        _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        return window
    }

    private func element(_ label: String, role: String? = nil, in window: NSWindow) async throws -> AXUIElement {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            if let found = try sidebarCleanupFindAX(windowTitle: window.title, label: label, role: role) {
                return found
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "Settings did not expose \(label)")
    }

    private func enabled(_ element: AXUIElement) throws -> Bool {
        var value: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value), .success)
        return try XCTUnwrap(value as? Bool)
    }

    private func captureRoot() throws -> URL? {
        try ProcessInfo.processInfo.environment["FUSION_74A_SETTINGS_CAPTURES"].map { path in
            try XCTUnwrap(DisposableTestRoot.isCapturePath(path, prefix: "fusion-74a-settings-")
                ? URL(fileURLWithPath: path, isDirectory: true) : nil,
                "Use a fresh physical fusion-74a-settings-UUID directory for 0.1 captures")
        }
    }

    private func capture(_ window: NSWindow, to destination: URL, revealing element: AXUIElement,
                         scale: CGFloat = 0.1) async throws {
        let host = try XCTUnwrap(window.contentView)
        host.layoutSubtreeIfNeeded()
        if let scroll = verticalScrollView(in: host), let document = scroll.documentView {
            let clip = scroll.contentView
            let bottom = document.isFlipped
                ? max(document.bounds.minY, document.bounds.maxY - clip.bounds.height)
                : document.bounds.minY
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: bottom))
            scroll.reflectScrolledClipView(clip)
        }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let position = try sidebarCleanupAXPosition(element)
        let screenTop = try XCTUnwrap(NSScreen.screens.first).frame.maxY
        let screenContent = window.convertToScreen(host.convert(host.bounds, to: nil))
        XCTAssertTrue(screenContent.contains(CGPoint(x: position.x, y: screenTop - position.y)),
            "The update control must be visible in the captured Settings viewport")
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let source = try XCTUnwrap(bitmap.cgImage)
        let width = max(1, Int((CGFloat(source.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(source.height) * scale).rounded()))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(output.representation(using: .png, properties: [:]))
            .write(to: destination, options: .withoutOverwriting)
    }

    private func verticalScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView,
           let document = scroll.documentView,
           document.bounds.height > scroll.contentView.bounds.height {
            return scroll
        }
        return view.subviews.lazy.compactMap { self.verticalScrollView(in: $0) }.first
    }
}

private struct SettingsFixture74A {
    let root: URL
    let app: URL
    let script: URL
    let defaults: UserDefaults

    @MainActor func controller(feed: NativeUpdateFeed = NativeUpdateFeed(), feedURL: URL? = nil,
                               profileFeeds: [NativeUpdateProfile: URL] = [:],
                               terminate: @escaping @MainActor () -> Void) -> NativeUpdateController {
        NativeUpdateController(feed: feed, feedURL: feedURL, installedAppURL: app,
            stagingParent: root, updaterScript: script, defaults: defaults, currentBuild: 431,
            currentVersion: "1.0.0", profileFeeds: profileFeeds, terminate: terminate)
    }
}

private final class Held74AUpdateURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var didStartDownload = false
    static var downloadStarted: Bool { lock.withLock { didStartDownload } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "fusion-update-74a.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/manifest" {
            let body = Data(#"{"version":"0.1.999","build":999999,"dmg_url":"https://fusion-update-74a.invalid/update.dmg","dmg_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dmg_size":131072,"minimum_macos":"14.0","release_notes":"Synthetic Settings update"}"#.utf8)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": String(body.count), "Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "131072", "Content-Type": "application/octet-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 0x41, count: 65_536))
            Self.lock.withLock { Self.didStartDownload = true }
            // Leave the body unfinished until checkNow is cancelled by the test.
        }
    }

    override func stopLoading() {}
}
