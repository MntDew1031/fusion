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
    func testFolderAccessRowsAndAddActionAreInline() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionSettingsInlineUI-\(UUID())")
        let services = NativeProjectServices(profileID: LocalProfileID(),
            projectStorage: ProjectGrantStorage(rootURL: root, budget: ProjectResourceBudget()))
        let workspace = WorkspaceStore()
        workspace.projects = services.makeWindow()
        addTeardownBlock { @MainActor in
            if let projects = workspace.projects { _ = await projects.close() }
        }
        let router = NativeSettingsWorkspaceRouter()
        let workspaceWindow = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 500, height: 400),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        workspaceWindow.isReleasedWhenClosed = false
        workspaceWindow.makeKeyAndOrderFront(nil)
        router.register(window: workspaceWindow, workspace: workspace)
        defer { router.unregister(workspace: workspace); workspaceWindow.orderOut(nil); workspaceWindow.close() }
        let suite = "FusionSettingsInlineUI-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(NativeSettingsTab.folderAccess.rawValue, forKey: NativeSettingsTab.storageKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = NSHostingView(rootView: AnyView(FusionSettingsView()
            .environment(router)
            .environment(NativeConnectionStore(metadata: NativeAccountMetadataStore(rootURL: root)))
            .environment(NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
                vault: SidebarCleanupModelVault()))
            .environment(NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
            .environment(NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false }))
            .defaultAppStorage(defaults)))
        let settingsWindow = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 700, height: 600),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.title = "Fusion Inline Folder Access \(UUID())"
        settingsWindow.contentView = host
        settingsWindow.makeKeyAndOrderFront(nil)
        defer { settingsWindow.orderOut(nil); settingsWindow.close() }
        let deadline = ContinuousClock.now + .seconds(5)
        var add: AXUIElement?
        repeat {
            host.layoutSubtreeIfNeeded()
            _ = settingsWindow.accessibilityChildren()
            add = try sidebarCleanupFindAX(window: settingsWindow, label: "Add folder", role: kAXButtonRole)
            if add != nil || ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        XCTAssertNotNil(add)
        XCTAssertNotNil(try sidebarCleanupFindAX(window: settingsWindow, label: "No saved folder permissions."))
    }

    func testExtensionsAndFolderAccessAppearInSettings() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        defer { fflush(stdout) }
        for (tab, expectedLabel) in [("extensions", "Tools & workflows"),
                                     ("folderAccess", "Open a workspace window to review saved folder permissions.")] {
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
            let buttonRole: String? = nil
            let deadline = ContinuousClock.now + .seconds(5)
            var exposedLabel: AXUIElement?
            repeat {
                host.layoutSubtreeIfNeeded()
                _ = window.accessibilityChildren()
                exposedLabel = try sidebarCleanupFindAX(window: window,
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
    func testInlineFolderAccessUsesExactLastKeyWorkspaceAndAddRoute() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FusionSettingsInline-\(UUID())")
        let services = NativeProjectServices(profileID: LocalProfileID(),
            projectStorage: ProjectGrantStorage(rootURL: root, budget: ProjectResourceBudget()))
        let first = WorkspaceStore(), second = WorkspaceStore()
        first.projects = services.makeWindow(); second.projects = services.makeWindow()
        addTeardownBlock { @MainActor in
            if let projects = first.projects { _ = await projects.close() }
            if let projects = second.projects { _ = await projects.close() }
        }
        let router = NativeSettingsWorkspaceRouter()
        let firstWindow = window(), secondWindow = window(), settingsWindow = window()
        defer {
            router.unregister(workspace: first); router.unregister(workspace: second)
            for window in [firstWindow, secondWindow, settingsWindow] { window.orderOut(nil); window.close() }
        }
        router.register(window: firstWindow, workspace: first)
        router.register(window: secondWindow, workspace: second)
        secondWindow.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: secondWindow)
        settingsWindow.makeKeyAndOrderFront(nil)
        XCTAssertTrue(router.folderAccessWorkspace === second)
        XCTAssertTrue(router.addFolderFromSettings(for: second))
        XCTAssertEqual(second.projects?.phase, .picking)
        XCTAssertEqual(first.projects?.phase, .idle)
        router.unregister(workspace: second)
        XCTAssertNil(router.folderAccessWorkspace)
        XCTAssertFalse(router.addFolderFromSettings(for: second))
    }

    func testModelLimitRequestCannotFallBackToDefaultAfterChatOrWorkspaceLoss() {
        let router = NativeSettingsWorkspaceRouter()
        let workspace = WorkspaceStore()
        let host = window()
        defer { host.orderOut(nil); host.close() }
        host.makeKeyAndOrderFront(nil)
        router.register(window: host, workspace: workspace)
        XCTAssertTrue(workspace.modelSettingsRouter === router)
        let unrelated = NativeChatModelSelectionKey(ownerID: LocalProfileID(), threadID: UUID())
        router.requestModelLimits(for: unrelated, workspace: workspace)
        XCTAssertEqual(router.modelLimitsScope, .unavailable)
        router.unregister(workspace: workspace)
        XCTAssertEqual(router.modelLimitsScope, .unavailable)
        router.clearModelLimitsRequest()
        XCTAssertEqual(router.modelLimitsScope, .defaultForNewChats)
    }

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
