import AppKit
import ApplicationServices
import SwiftUI
import XCTest
@testable import FusionMac

/// Source RED for parity #84. The saved connector is a synthetic in-memory fixture;
/// changing the endpoint must not make an untested draft savable.
@MainActor final class Native74CModelDraftTestGateTests: XCTestCase {
    private var savedFixture: NativeModelConnection {
        .init(kind: .custom, baseURL: "http://127.0.0.1:42421/v1", modelID: "fixture-model")
    }

    func testChangedEndpointRequiresTestButUnchangedConnectionCanSave() {
        let saved = savedFixture
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .custom, connections: [saved])
        XCTAssertTrue(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved))
        draft.changeEndpoint("http://127.0.0.1:42422/v1")
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved),
                       "Changing the endpoint must require a successful test before Save")
    }

    func testChangedProviderAndKeyIntentRequireTestButModelOnlyChangeCanSave() {
        let saved = savedFixture
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .custom, connections: [saved])
        draft.updateModelID("another-fixture-model")
        XCTAssertTrue(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved),
                      "The web contract allows a model-only edit on the unchanged connection")
        draft.kind = .litellm
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved),
                       "Changing provider must invalidate an untested connection")
        draft.kind = .custom
        draft.apiKey = "synthetic-only"
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved),
                       "Replacing a key must invalidate an untested connection")
        draft.apiKey = ""
        draft.removeSavedKey = true
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved),
                       "Removing a key must invalidate an untested connection")
    }

    func testSuccessfulCatalogResultAdmitsOnlyTheExactTestedDraft() {
        let saved = savedFixture
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .custom, connections: [saved])
        draft.changeEndpoint("http://127.0.0.1:42422/v1")
        draft.apiKey = "synthetic-only"
        let tested = NativeModelSettingsConnectionTest(draft: draft, outcome: .listed(["fixture-model"]))
        XCTAssertTrue(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
            savedConnection: saved, tested: tested))
        var changed = draft
        changed.changeEndpoint("http://127.0.0.1:42423/v1")
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: changed,
            savedConnection: saved, tested: tested))
        changed = draft; changed.apiKey = "different-synthetic-only"
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: changed,
            savedConnection: saved, tested: tested))
        changed = draft; changed.kind = .litellm
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: changed,
            savedConnection: saved, tested: tested))
        changed = draft; changed.updateModelID("other-model")
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: changed,
            savedConnection: saved, tested: tested))
        let missing = NativeModelSettingsConnectionTest(draft: draft, outcome: .listed(["other-model"]))
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
            savedConnection: saved, tested: missing))
    }

    func testListedCatalogAdmitsSelectingAdvertisedModelAfterBlankOrUnlistedDraft() {
        let saved = savedFixture
        for initialModel in ["", "not-in-catalog"] {
            var draft = NativeModelSettingsDraft()
            draft.load(kind: .custom, connections: [saved])
            draft.changeEndpoint("http://127.0.0.1:42422/v1")
            draft.updateModelID(initialModel)
            let tested = NativeModelSettingsConnectionTest(draft: draft,
                outcome: .listed(["listed-model", "other-listed-model"]))
            XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
                savedConnection: saved, tested: tested))
            draft.selectDiscoveredModel(.init(id: "listed-model", contextLimit: nil))
            XCTAssertTrue(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
                savedConnection: saved, tested: tested),
                "Choosing an advertised model should use the successful test of this connection")
            draft.updateModelID("unlisted-after-test")
            XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
                savedConnection: saved, tested: tested))
        }
    }

    func testUnsupportedListingFallbackNeedsManualExactModelAndFailureHasNoReceipt() {
        let saved = savedFixture
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .custom, connections: [saved])
        draft.changeEndpoint("http://127.0.0.1:42422/v1")
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
            savedConnection: saved, tested: nil), "Network or authentication failure must not grant Save")
        let notManual = NativeModelSettingsConnectionTest(draft: draft, outcome: .unsupportedListing)
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
            savedConnection: saved, tested: notManual))
        draft.updateModelID("manual-fixture-model")
        let manual = NativeModelSettingsConnectionTest(draft: draft, outcome: .unsupportedListing)
        XCTAssertTrue(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
            savedConnection: saved, tested: manual))
        draft.updateModelID("different-model")
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft,
            savedConnection: saved, tested: manual))
    }

    func testChangedEndpointCannotSaveWithoutMatchingConnectionTest() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let store = NativeModelConnectionStore(
            preferences: DraftGatePreferences(), vault: DraftGateVault(),
            catalog: DraftGateCatalog(),
            initialConnections: [.init(kind: .custom, baseURL: "http://127.0.0.1:42421/v1", modelID: "fixture-model")])
        await store.load()
        try await store.save(kind: .custom, baseURL: "http://127.0.0.1:42421/v1",
                             modelID: "fixture-model", apiKeyUpdate: .unchanged)
        let original = try XCTUnwrap(store.connections.first { $0.kind == .custom })
        XCTAssertEqual(store.selectedKind, .custom)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                  openBrowser: { _ in false })

        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let host = NSHostingView(rootView: ModelsSettingsView(showsSubscriptionAccounts: false)
            .environment(store).environment(codex).environment(claude)
            .frame(width: 680, height: 900))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Model draft test gate " + UUID().uuidString
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        let deadline = ContinuousClock.now + .seconds(5)
        var saveButton: AXUIElement?
        var endpointField: AXUIElement?
        repeat {
            host.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            saveButton = try sidebarCleanupFindAX(windowTitle: window.title,
                                                   label: "Save Connection", role: kAXButtonRole)
            // SwiftUI may expose the TextField's current value instead of its
            // visible prompt as the AX label. Match the synthetic endpoint value.
            endpointField = try sidebarCleanupFindAX(windowTitle: window.title,
                                                      label: original.baseURL, role: kAXTextFieldRole)
            if saveButton == nil || endpointField == nil { try await Task.sleep(for: .milliseconds(25)) }
        } while (saveButton == nil || endpointField == nil) && ContinuousClock.now < deadline
        guard let field = endpointField else {
            let candidates = try sidebarCleanupMatchingAX(windowTitle: window.title,
                                                           label: nil, role: kAXTextFieldRole, limit: 20)
            let values = candidates.map { candidate -> String in
                var value: CFTypeRef?
                return AXUIElementCopyAttributeValue(candidate, kAXValueAttribute as CFString, &value) == .success
                    ? (value as? String ?? "<non-text>") : "<unavailable>"
            }
            XCTFail("Synthetic endpoint field missing; AX text field values: \(values)")
            return
        }
        XCTAssertEqual(AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString,
                                                     "http://127.0.0.1:42422/v1" as CFTypeRef), .success)
        var endpointValue: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &endpointValue), .success)
        XCTAssertEqual(endpointValue as? String, "http://127.0.0.1:42422/v1")
        host.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()
        let button = try XCTUnwrap(sidebarCleanupFindAX(windowTitle: window.title,
                                                         label: "Save Connection", role: kAXButtonRole))
        var enabled: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(button, kAXEnabledAttribute as CFString, &enabled), .success)
        if (enabled as? NSNumber)?.boolValue == true {
            XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
        }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(store.connections.first { $0.kind == .custom }, original,
                       "Save must reject an untested changed endpoint and preserve the saved connector")
    }
}

@MainActor private final class DraftGatePreferences: NativeModelPreferences {
    private var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private struct DraftGateVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}

private struct DraftGateCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        ["fixture-model"]
    }
}
