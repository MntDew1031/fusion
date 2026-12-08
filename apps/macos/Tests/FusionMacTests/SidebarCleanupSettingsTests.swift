import AppKit
import ApplicationServices
import Darwin
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

final class SidebarCleanupSettingsTests: XCTestCase {
    func testExtensionsAndFolderAccessHaveSettingsDestinations() {
        XCTAssertNotNil(NativeSettingsTab(rawValue: "extensions"))
        XCTAssertNotNil(NativeSettingsTab(rawValue: "folderAccess"))
    }
}

@MainActor final class SidebarCleanupSettingsViewTests: XCTestCase {
    func testExtensionsAndFolderAccessAppearInSettings() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        defer { fflush(stdout) }
        for (tab, expectedLabel) in [("extensions", "Skills, tools & workflows"),
                                     ("folderAccess", "Manage folder access")] {
            let suite = "FusionSettings285-\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(tab, forKey: NativeSettingsTab.storageKey)
            defer { defaults.removePersistentDomain(forName: suite) }
            let host = NSHostingView(rootView: AnyView(FusionSettingsView()
                .environment(NativeSettingsWorkspaceRouter())
                .environment(NativeConnectionStore(metadata: NativeAccountMetadataStore(
                    rootURL: FileManager.default.temporaryDirectory.appendingPathComponent(suite))))
                .environment(NativeModelConnectionStore(
                    preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
                    vault: SidebarCleanupModelVault()))
                .environment(NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
                .environment(NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
                .defaultAppStorage(defaults)))
            let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 600),
                styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Fusion Settings 285 \(tab) \(UUID())"
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }
            let buttonRole: String? = tab == "folderAccess" ? kAXButtonRole : nil
            let deadline = ContinuousClock.now + .seconds(5)
            var exposedLabel: AXUIElement?
            repeat {
                host.layoutSubtreeIfNeeded()
                _ = window.accessibilityChildren()
                exposedLabel = try sidebarCleanupFindAX(windowTitle: window.title,
                    label: expectedLabel, role: buttonRole)
                if exposedLabel != nil || ContinuousClock.now >= deadline { break }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            XCTAssertNotNil(exposedLabel, "Settings tab \(tab) must expose \(expectedLabel) within five seconds")
        }
    }

}

private struct SidebarCleanupModelVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

@MainActor final class SidebarCleanupWorkspaceRouterTests: XCTestCase {
    func testFolderAccessTargetsLastKeyWorkspaceAndNeverFallsBackAfterClose() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionSettings285-\(UUID())")
        let services = NativeProjectServices(profileID: LocalProfileID(),
            projectStorage: ProjectGrantStorage(rootURL: root, budget: ProjectResourceBudget()))
        let first = WorkspaceStore(), second = WorkspaceStore()
        first.projects = services.makeWindow()
        second.projects = services.makeWindow()
        addTeardownBlock { @MainActor in
            if let projects = first.projects { _ = await projects.close() }
            if let projects = second.projects { _ = await projects.close() }
        }
        let router = NativeSettingsWorkspaceRouter()
        let firstWindow = window(), secondWindow = window(), settingsWindow = window()
        defer {
            router.unregister(workspace: first)
            router.unregister(workspace: second)
            for window in [firstWindow, secondWindow, settingsWindow] { window.orderOut(nil); window.close() }
        }
        router.register(window: firstWindow, workspace: first)
        router.register(window: secondWindow, workspace: second)
        firstWindow.makeKeyAndOrderFront(nil)
        secondWindow.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: secondWindow)
        settingsWindow.makeKeyAndOrderFront(nil)
        XCTAssertTrue(router.canManageFolderAccess)
        XCTAssertTrue(router.requestFolderAccess())
        XCTAssertTrue(router.isShowingFolderAccess(for: second))
        XCTAssertFalse(router.isShowingFolderAccess(for: first))
        XCTAssertFalse(router.requestFolderAccess(), "A second Settings action must not open another sheet")

        settingsWindow.makeKeyAndOrderFront(nil)
        router.register(window: secondWindow, workspace: second)
        XCTAssertTrue(router.isShowingFolderAccess(for: second), "Repeated attachment must keep the exact target")
        router.unregister(workspace: second)
        XCTAssertFalse(router.isShowingFolderAccess(for: second))
        XCTAssertFalse(router.canManageFolderAccess, "Do not choose another workspace automatically")
        firstWindow.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: firstWindow)
        XCTAssertTrue(router.requestFolderAccess())
        XCTAssertTrue(router.isShowingFolderAccess(for: first))
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 500, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }
}
