import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeCustomCatalogQATests: XCTestCase {
    func testProductionCannotSelectCustomCatalogCompositionThroughSettings() {
#if FUSION_CUSTOM_CATALOG_QA_PROFILE
        XCTAssertEqual(NativeSettingsTab.availableTabs, [.models, .general])
#else
        XCTAssertEqual(NativeSettingsTab.availableTabs, NativeSettingsTab.allCases)
        XCTAssertFalse(NativeSettingsTab.allCases.contains { $0.rawValue == "customCatalogQA" })
#endif
    }

#if FUSION_CUSTOM_CATALOG_QA_PROFILE
    private let endpoint = "http://127.0.0.1:18080/v1"

    func testOnlyExactPinnedNumericLoopbackCustomEndpointIsAdmitted() throws {
        XCTAssertTrue(NativeCustomCatalogQA.validEndpoint(endpoint))
        XCTAssertNoThrow(try NativeCustomCatalogQA.admit(kind: .custom, endpoint: endpoint, pinned: endpoint))
        for invalid in ["http://localhost:18080/v1", "http://127.0.0.2:18080/v1", "https://127.0.0.1:18080/v1",
                        "http://127.0.0.1:18081/v1", "http://127.0.0.1:018080/v1", "http://127.0.0.1:0/v1",
                        "http://127.0.0.1:65536/v1", "http://127.0.0.1:18080/v1/", "http://127.0.0.1:18080/v1?x=1",
                        "http://127.0.0.1:18080/v1#fragment", "http://key@127.0.0.1:18080/v1",
                        "http://10.168.1.1:18080/v1", "https://api.openai.com/v1"] {
            XCTAssertThrowsError(try NativeCustomCatalogQA.admit(kind: .custom, endpoint: invalid, pinned: endpoint)) {
                XCTAssertEqual($0 as? NativeModelConnectionError, .customCatalogQAOnly)
            }
        }
        for kind in NativeLocalProviderKind.allCases where kind != .custom {
            XCTAssertThrowsError(try NativeCustomCatalogQA.admit(kind: kind, endpoint: endpoint, pinned: endpoint))
        }
    }

    func testStoreRejectsForbiddenRoutesBeforeCatalogAndKeepsOneConnection() async throws {
        let suite = "fusion.custom-catalog.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = RecordingCatalog()
        let store = NativeCustomCatalogQA.modelStore(endpoint: endpoint, defaults: defaults, catalog: catalog)
        await store.load()
        XCTAssertEqual(store.selectedKind, .custom)
        XCTAssertTrue(store.connections.isEmpty)
        for (kind, requested) in [(NativeLocalProviderKind.openai, "https://api.openai.com/v1"),
                                  (.custom, "http://localhost:18080/v1"), (.custom, "http://127.0.0.1:18081/v1")] {
            do {
                _ = try await store.discoveredModels(kind: kind, baseURL: requested, apiKeyUpdate: .replace("synthetic-only"))
                XCTFail("Forbidden discovery was admitted")
            } catch { XCTAssertEqual(error as? NativeModelConnectionError, .customCatalogQAOnly) }
            do {
                try await store.save(kind: kind, baseURL: requested, modelID: "listed", apiKeyUpdate: .replace("synthetic-only"))
                XCTFail("Forbidden connection was saved")
            } catch { XCTAssertEqual(error as? NativeModelConnectionError, .customCatalogQAOnly) }
        }
        let deniedCalls = await catalog.calls
        XCTAssertEqual(deniedCalls, 0)
        XCTAssertNil(defaults.data(forKey: UserDefaultsNativeModelPreferences.key))
        try await store.save(kind: .custom, baseURL: endpoint, modelID: "listed", apiKeyUpdate: .replace("synthetic-only"))
        let models = try await store.discoveredModels(kind: .custom, baseURL: endpoint, apiKeyUpdate: .unchanged)
        XCTAssertEqual(models.map(\.id), ["listed"])
        XCTAssertEqual(try store.configuration().apiKey, "synthetic-only")
        try await store.selectModel("manual", for: .custom)
        XCTAssertEqual(store.connections.count, 1)
        XCTAssertEqual(try store.configuration().provider.modelId, "manual")
        XCTAssertThrowsError(try store.select(.ollama))
        let reopened = NativeCustomCatalogQA.modelStore(endpoint: endpoint, defaults: defaults, catalog: catalog)
        await reopened.load()
        XCTAssertEqual(reopened.connections, store.connections)
        XCTAssertNil(try reopened.configuration().apiKey, "The synthetic key must be memory-only")
        let persisted = try XCTUnwrap(defaults.data(forKey: UserDefaultsNativeModelPreferences.key))
        XCTAssertFalse(String(decoding: persisted, as: UTF8.self).contains("synthetic-only"))
    }

    func testPreferencesRejectMultipleConnectionsWithoutReplacingSavedBytes() async throws {
        let suite = "fusion.custom-catalog.preferences." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = NativeCustomCatalogQA.modelStore(endpoint: endpoint, defaults: defaults, catalog: RecordingCatalog())
        await store.load()
        try await store.save(kind: .custom, baseURL: endpoint, modelID: "listed", apiKeyUpdate: .remove)
        let original = try XCTUnwrap(defaults.data(forKey: UserDefaultsNativeModelPreferences.key))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        let connections = try XCTUnwrap(object["connections"] as? [[String: Any]])
        object["connections"] = connections + connections
        let duplicated = try JSONSerialization.data(withJSONObject: object)
        let preferences = NativeCustomCatalogQA.Preferences(defaults: defaults, endpoint: endpoint)
        XCTAssertThrowsError(try preferences.write(duplicated))
        XCTAssertEqual(defaults.data(forKey: UserDefaultsNativeModelPreferences.key), original)
        defaults.set(duplicated, forKey: UserDefaultsNativeModelPreferences.key)
        let reopened = NativeCustomCatalogQA.modelStore(endpoint: endpoint, defaults: defaults, catalog: RecordingCatalog())
        await reopened.load()
        XCTAssertTrue(reopened.hasUnavailablePreferences)
        XCTAssertTrue(reopened.connections.isEmpty)
        XCTAssertThrowsError(try reopened.configuration())
        XCTAssertEqual(defaults.data(forKey: UserDefaultsNativeModelPreferences.key), duplicated)
    }

    func testMemoryCredentialsRefuseOtherPartitionsAndRuntimeCannotDispatch() async throws {
        let vault = NativeCustomCatalogQA.MemoryCredentials(endpoint: endpoint)
        try await vault.save("synthetic-only", kind: .custom, endpoint: endpoint)
        do {
            _ = try await vault.load(kind: .openai, endpoint: endpoint)
            XCTFail("Credential escaped its Custom partition")
        } catch { XCTAssertEqual(error as? NativeModelConnectionError, .customCatalogQAOnly) }
        let other = NativeCustomCatalogQA.MemoryCredentials(endpoint: endpoint)
        let absent = try await other.load(kind: .custom, endpoint: endpoint)
        XCTAssertNil(absent)
        let runtime = NativeCustomCatalogQA.DeniedRuntime()
        let request = try NativeRuntimeGenerateRequest(prompt: "synthetic", provider:
            NativeModelConnection(kind: .custom, baseURL: endpoint, modelID: "listed").provider)
        XCTAssertFalse(runtime.supportsPreparedRuns(for: request))
        do {
            for try await _ in runtime.events(for: request) { XCTFail("QA must not emit a provider event") }
            XCTFail("QA runtime must refuse")
        } catch { XCTAssertEqual(error as? NativeModelConnectionError, .customCatalogQAOnly) }
        let cleanup = await runtime.cleanup(requestID: request.requestID, mode: .cancel)
        XCTAssertEqual(cleanup, .settled)
    }
#endif
}

#if FUSION_CUSTOM_CATALOG_QA_PROFILE
private actor RecordingCatalog: NativeModelCatalog {
    private(set) var calls = 0
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        calls += 1
        return ["listed"]
    }
}
#endif
