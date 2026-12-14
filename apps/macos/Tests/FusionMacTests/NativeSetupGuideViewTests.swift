import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeSetupGuideViewTests: XCTestCase {
    func testFreshProfileNeedsModelAndSavedConnectionSurvivesReopen() async throws {
        let suite = "FusionSetupGuideSaved-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func store() -> NativeModelConnectionStore {
            NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
                vault: GuideFixtureVault(), catalog: GuideFixtureCatalog(),
                contextProbe: NativeModelContextProbe(transport: GuideFixtureHTTP()))
        }
        let fresh = store()
        await fresh.load()
        XCTAssertFalse(fresh.hasSavedModelConnection)
        XCTAssertFalse(fresh.connections.isEmpty, "The developer default is not a saved onboarding choice")
        let route = NativeModelConnection.developerDefault
        try await fresh.save(kind: route.kind, baseURL: route.baseURL, modelID: "fixture-model",
                             apiKeyUpdate: .unchanged)
        XCTAssertTrue(fresh.hasSavedModelConnection)
        let reopened = store()
        await reopened.load()
        XCTAssertTrue(reopened.hasSavedModelConnection)
        XCTAssertEqual(reopened.connections.first?.modelID, "fixture-model")
    }

    func testEmptyCatalogCannotAdmitModelSave() async throws {
        let suite = "FusionSetupGuideEmpty-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = GuideFixtureCatalog(mode: .empty)
        let store = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
            vault: GuideFixtureVault(), catalog: catalog,
            contextProbe: NativeModelContextProbe(transport: GuideFixtureHTTP()))
        await store.load()
        let route = NativeModelConnection.developerDefault
        let loaded = try await store.discoveredModels(kind: route.kind, baseURL: route.baseURL,
            apiKeyUpdate: .unchanged)
        XCTAssertTrue(loaded.isEmpty)
        let emptyCalls = await catalog.calls
        XCTAssertEqual(emptyCalls, 1)
        var draft = NativeModelSettingsDraft()
        draft.load(kind: route.kind, connections: store.connections)
        let test = NativeModelSettingsConnectionTest(draft: draft, outcome: .listed([]))
        XCTAssertFalse(test.admits(draft))
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
            savedConnection: nil, tested: test))
    }

    func testUnavailableLoopbackLeavesConnectionUnsaved() async throws {
        let suite = "FusionSetupGuideUnavailable-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = GuideFixtureCatalog(mode: .unavailable)
        let store = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
            vault: GuideFixtureVault(), catalog: catalog,
            contextProbe: NativeModelContextProbe(transport: GuideFixtureHTTP()))
        await store.load()
        let route = NativeModelConnection.developerDefault
        do {
            _ = try await store.discoveredModels(kind: route.kind, baseURL: route.baseURL,
                apiKeyUpdate: .unchanged)
            XCTFail("Unavailable synthetic loopback must fail discovery")
        } catch { }
        let unavailableCalls = await catalog.calls
        XCTAssertEqual(unavailableCalls, 1)
        XCTAssertFalse(store.hasSavedModelConnection)
    }

    func testBuiltInModelPresetWaitsForAnExplicitOpenBeforeCatalogDiscovery() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let suite = "FusionSetupGuideCatalog-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = GuideFixtureCatalog()
        let connections = NativeModelConnectionStore(
            preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
            vault: GuideFixtureVault(), catalog: catalog,
            contextProbe: NativeModelContextProbe(transport: GuideFixtureHTTP()))
        await connections.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: connections)
        let picker = ChatModelPicker(disabled: false)
            .environment(connections).environment(selection)
            .environment(NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                openBrowser: { _ in false }))
            .environment(NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                openBrowser: { _ in false }))
            .defaultAppStorage(defaults)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 540, height: 332),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Fusion Catalog Test \(UUID())"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: picker)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        _ = try await find("chat.modelChooser", window: window, role: kAXButtonRole)
        try await Task.sleep(for: .milliseconds(150))
        let beforeOpen = await catalog.calls
        XCTAssertEqual(beforeOpen, 0)
        try await press("chat.modelChooser", window: window)
        let deadline = ContinuousClock.now + .seconds(5)
        while await catalog.calls == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let afterOpen = await catalog.calls
        XCTAssertGreaterThan(afterOpen, 0)
    }

    func testGuideSkipsOptionalStepsAndRoutesExplicitSyncActionToAccount() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 620, height: 530),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Fusion Setup Guide Test \(UUID())"
        window.isReleasedWhenClosed = false
        var settings: [NativeSettingsTab] = []
        var projectOpens = 0
        var closes = 0
        let guide = NativeSetupGuideView(canOpenProject: true,
            openProject: { projectOpens += 1; return true },
            openSettings: { settings.append($0) }, close: { closes += 1 })
        window.contentView = NSHostingView(rootView: guide)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        _ = try await find("Welcome to Fusion", window: window)
        try await press("Continue", window: window)
        _ = try await find("Connect a model", window: window)
        try await press("Skip for now", window: window)
        _ = try await find("Open a project folder", window: window)
        try await press("Skip", window: window)
        _ = try await find("Sync (optional)", window: window)
        XCTAssertEqual(settings, [])
        XCTAssertEqual(projectOpens, 0)
        try await press("Not now", window: window)
        XCTAssertEqual(closes, 1)
        XCTAssertEqual(settings, [])

        // Recreating the guide as Help does starts at the welcome step.
        window.contentView = NSHostingView(rootView: guide)
        _ = try await find("Welcome to Fusion", window: window)
        try await press("Continue", window: window)
        try await press("Skip for now", window: window)
        _ = try await find("Open a project folder", window: window)
        try await press("Skip", window: window)
        try await press("Set up sync", window: window)
        XCTAssertEqual(settings, [.account])
        XCTAssertEqual(projectOpens, 0)
        XCTAssertEqual(closes, 2)
    }

    private func find(_ label: String, window: NSWindow, role: String? = nil) async throws -> AXUIElement {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if let element = try sidebarCleanupFindAX(windowTitle: window.title, label: label, role: role) {
                return element
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "The guide must expose \(label)")
    }

    private func press(_ label: String, window: NSWindow) async throws {
        let button = try await find(label, window: window, role: kAXButtonRole)
        XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
        await Task.yield()
    }
}

private actor GuideFixtureCatalog: NativeModelCatalog {
    enum Mode { case listed, empty, unavailable }
    let mode: Mode
    private(set) var calls = 0
    init(mode: Mode = .listed) { self.mode = mode }
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        calls += 1
        switch mode {
        case .listed: return ["fixture-model"]
        case .empty: return []
        case .unavailable: throw NativeModelConnectionError.notConfigured
        }
    }
}

private struct GuideFixtureVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private struct GuideFixtureHTTP: NativeHTTPTransport {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        throw NativeModelConnectionError.notConfigured
    }
}
