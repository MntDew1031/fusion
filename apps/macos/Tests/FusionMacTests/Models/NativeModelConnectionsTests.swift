import Foundation
import Security
import XCTest
@testable import FusionMac

final class NativeModelEndpointTests: XCTestCase {

    func testPublicProviderAdmissionIsPinnedToItsHTTPSAPI() throws {
        let fixtures = [
            ("openai", "https://api.openai.com/v1", "https://openrouter.ai/api/v1"),
            ("openrouter", "https://openrouter.ai/api/v1", "https://api.openai.com/v1"),
            ("anthropic", "https://api.anthropic.com/v1", "https://api.openai.com/v1"),
        ]
        for (name, endpoint, other) in fixtures {
            guard let kind = NativeLocalProviderKind(rawValue: name) else {
                XCTFail("Missing native provider \(name)")
                continue
            }
            XCTAssertEqual(try NativeModelEndpoint.canonicalBaseURL(endpoint, kind: kind), endpoint)
            for rejected in [other, endpoint.replacingOccurrences(of: "https:", with: "http:"),
                             "https://127.0.0.1/v1", endpoint + "?redirect=yes", endpoint + "/extra",
                             endpoint.replacingOccurrences(of: "/v1", with: ":8443/v1")] {
                XCTAssertThrowsError(try NativeModelEndpoint.canonicalBaseURL(rejected, kind: kind), rejected)
            }
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "fixture",
                provider: .init(kind: kind, providerId: name, modelId: "fixture-model",
                                baseUrl: endpoint, networkRoute: .init(path: .tailscale))))
        }
        for (_, endpoint, _) in fixtures {
            XCTAssertThrowsError(try NativeModelEndpoint.canonicalBaseURL(endpoint, kind: .custom))
        }
    }

    func testCanonicalEndpointPreservesProxyAndNormalizesVersionExactlyOnce() throws {
        XCTAssertEqual(try NativeModelEndpoint.canonicalBaseURL(" http://10.168.1.146:31031/proxy/ ", kind: .litellm), "http://10.168.1.146:31031/proxy/v1")
        XCTAssertEqual(try NativeModelEndpoint.canonicalBaseURL("http://LOCALHOST:80/v1/", kind: .custom), "http://localhost/v1")
        XCTAssertEqual(try NativeModelEndpoint.canonicalBaseURL("http://[::1]:8080", kind: .llamacpp), "http://[::1]:8080/v1")
    }
    func testRejectsNonlocalAndAmbiguousDestinations() {
        for input in ["https://example.com", "http://8.8.8.8", "http://127.1", "http://0177.0.0.1", "http://user@127.0.0.1", "http://127.0.0.1?key=x", "http://127.0.0.1/#x", "http://127.0.0.1/a//b", "http://127.0.0.1/a/../b", "http://127.0.0.1/%61", "http://127.0.0.1/a\\b", "http://127.0.0.1/a\nb"] {
            XCTAssertThrowsError(try NativeModelEndpoint.canonicalBaseURL(input, kind: .custom), input)
        }
    }
    func testIPv6UsesAddressBitsAndCanonicalKeyIdentity() throws {
        for input in ["http://[fc0::1]", "http://[fd::1]", "http://[fe8::1]", "http://[2001:db8::1]"] {
            XCTAssertThrowsError(try NativeModelEndpoint.canonicalBaseURL(input, kind: .custom), input)
        }
        for input in ["http://[fc00::1]", "http://[fd00::1]", "http://[fe80::1]", "http://[febf::1]"] {
            XCTAssertNoThrow(try NativeModelEndpoint.canonicalBaseURL(input, kind: .custom), input)
        }
        XCTAssertEqual(try NativeModelEndpoint.canonicalBaseURL("http://[0:0:0:0:0:0:0:1]", kind: .custom), "http://[::1]/v1")
    }
    func testLocalhostLabelsAndDurableUTF8ModelLimit() throws {
        for input in ["http://localhost:", "http://.localhost", "http://-a.localhost", "http://a..localhost", "http://a-.localhost", "http://" + String(repeating: "a", count: 64) + ".localhost"] {
            XCTAssertThrowsError(try NativeModelEndpoint.canonicalBaseURL(input, kind: .custom), input)
        }
        XCTAssertEqual(try NativeModelEndpoint.canonicalBaseURL("HTTP://a-1.LOCALHOST:80", kind: .custom), "http://a-1.localhost/v1")
        XCTAssertTrue(NativeModelEndpoint.validModelID(String(repeating: "é", count: 100)))
        XCTAssertFalse(NativeModelEndpoint.validModelID(String(repeating: "é", count: 101)))
    }
    func testEphemeralKeyIsInWireOnlyAndRejectsHeaderInjection() throws {
        let configuration = NativeModelConfiguration(provider: .developerDefault, apiKey: "synthetic-key")
        let request = try NativeRuntimeGenerateRequest(prompt: "hello", provider: configuration.provider, apiKey: configuration.apiKey)
        let data = try NativeRuntimeWireCodec.generate(request)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((object["provider"] as? [String: Any])?["apiKey"] as? String, "synthetic-key")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(configuration.provider), as: UTF8.self).contains("synthetic-key"))
        for key in ["", "a\r\nb", String(repeating: "x", count: 1001)] {
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "hello", provider: .developerDefault, apiKey: key))
        }
    }
    func testAnthropicRequestRejectsMissingKeyBeforeWireEncoding() throws {
        let provider = NativeLocalModelProvider(kind: .anthropic, providerId: "anthropic",
            modelId: "fixture-model", baseUrl: "https://api.anthropic.com/v1")
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "fixture", provider: provider))
        let request = try NativeRuntimeGenerateRequest(prompt: "fixture", provider: provider,
            apiKey: "synthetic-key")
        let wire = try NativeRuntimeWireCodec.generate(request)
        XCTAssertTrue(String(decoding: wire, as: UTF8.self).contains("synthetic-key"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(provider), as: UTF8.self).contains("synthetic-key"))
    }
}

@MainActor private final class MemoryModelPreferences: NativeModelPreferences {
    var data: Data?
    var refusesWrite = false
    func read() throws -> Data? { data }
    func write(_ value: Data) throws {
        if refusesWrite { throw NativeModelConnectionError.preferencesUnavailable }
        data = value
    }
}
private final class MemoryModelKeychain: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func write(_ data: Data, account: String) throws { lock.lock(); defer { lock.unlock() }; values[account] = data }
    func read(account: String) throws -> Data? { lock.lock(); defer { lock.unlock() }; return values[account] }
    func remove(account: String) throws { lock.lock(); defer { lock.unlock() }; values.removeValue(forKey: account) }
    func corruptAll() { lock.lock(); defer { lock.unlock() }; for key in values.keys { values[key] = Data([0xff]) } }
    var accounts: [String] { lock.lock(); defer { lock.unlock() }; return Array(values.keys) }
}
private actor RecordingModelCatalog: NativeModelCatalog {
    var requests: [(NativeLocalProviderKind, String, String?)] = []
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        requests.append((kind, baseURL, apiKey)); return ["fixture-model"]
    }
    func last() -> (NativeLocalProviderKind, String, String?)? { requests.last }
}

@MainActor final class NativeModelConnectionStoreTests: XCTestCase {
    func testSaveReloadSwitchAndEphemeralSnapshotNeverPersistKey() async throws {
        let preferences = MemoryModelPreferences(), backend = MemoryModelKeychain()
        let vault = KeychainNativeModelCredentialVault(backend: backend)
        let store = NativeModelConnectionStore(preferences: preferences, vault: vault)
        XCTAssertThrowsError(try store.configuration())
        await store.load()
        XCTAssertEqual(try store.configuration().provider, .developerDefault)
        try await store.save(kind: .litellm, baseURL: "http://10.168.1.146:31031", modelID: "fixture-model", apiKeyUpdate: .replace("synthetic-key"))
        let frozen = try store.configuration()
        XCTAssertEqual(frozen.apiKey, "synthetic-key")
        XCTAssertTrue(store.hasSavedKey(for: .litellm, baseURL: "http://10.168.1.146:31031/v1/"))
        let bytes = try XCTUnwrap(preferences.data)
        let text = String(decoding: bytes, as: UTF8.self)
        XCTAssertFalse(text.contains("synthetic-key")); XCTAssertFalse(text.contains("apiKey"))
        XCTAssertFalse(text.contains("hasSavedKey"))
        let reopened = NativeModelConnectionStore(preferences: preferences, vault: vault)
        await reopened.load()
        XCTAssertEqual(try reopened.configuration().apiKey, "synthetic-key")
        try reopened.select(.ollama)
        XCTAssertNil(try reopened.configuration().apiKey)
        XCTAssertEqual(frozen.provider.kind, .litellm); XCTAssertEqual(frozen.apiKey, "synthetic-key")
        XCTAssertThrowsError(try reopened.select(.llamacpp))
        XCTAssertEqual(backend.accounts.count, 1)
        XCTAssertTrue(backend.accounts.allSatisfy { $0.count == 64 && !$0.contains("192") })
    }
    func testKeysArePartitionedByKindAndCanonicalEndpointIncludingDiscovery() async throws {
        let vault = KeychainNativeModelCredentialVault(backend: MemoryModelKeychain()), catalog = RecordingModelCatalog()
        let store = NativeModelConnectionStore(preferences: MemoryModelPreferences(), vault: vault, catalog: catalog)
        await store.load()
        let first = "http://10.168.1.10:8000", second = "http://10.168.1.11:8000"
        try await store.save(kind: .custom, baseURL: first, modelID: "m", apiKeyUpdate: .replace("first-key"))
        _ = try await store.models(kind: .custom, baseURL: second, apiKeyUpdate: .unchanged)
        let discovered = await catalog.last()
        XCTAssertNil(discovered?.2)
        try await store.save(kind: .custom, baseURL: second, modelID: "m", apiKeyUpdate: .unchanged)
        XCTAssertNil(try store.configuration().apiKey)
        XCTAssertFalse(store.hasSavedKey(for: .custom, baseURL: first))
        try await store.save(kind: .litellm, baseURL: first, modelID: "m", apiKeyUpdate: .unchanged)
        XCTAssertNil(try store.configuration().apiKey)
        try await store.save(kind: .custom, baseURL: first + "/v1/", modelID: "m", apiKeyUpdate: .unchanged)
        XCTAssertEqual(try store.configuration().apiKey, "first-key")
        try await store.save(kind: .custom, baseURL: first, modelID: "m", apiKeyUpdate: .remove)
        XCTAssertNil(try store.configuration().apiKey)
        let removed = try await vault.load(kind: .custom, endpoint: first)
        XCTAssertNil(removed)
    }
    func testAnthropicAPIKeyAndSubscriptionIdentityStaySeparateAcrossReload() async throws {
        let preferences = MemoryModelPreferences(), backend = MemoryModelKeychain()
        let vault = KeychainNativeModelCredentialVault(backend: backend)
        let store = NativeModelConnectionStore(preferences: preferences, vault: vault)
        await store.load()
        try await store.save(kind: .anthropic, baseURL: "https://api.anthropic.com/v1",
                             modelID: "fixture-model", apiKeyUpdate: .replace("synthetic-anthropic-key"))
        XCTAssertEqual(try store.configuration().provider.providerId, "anthropic")
        XCTAssertEqual(try store.configuration().apiKey, "synthetic-anthropic-key")
        XCTAssertFalse(String(decoding: try XCTUnwrap(preferences.data), as: UTF8.self).contains("synthetic-anthropic-key"))
        XCTAssertTrue(NativeLocalProviderKind.claude.isSubscription)
        XCTAssertFalse(NativeLocalProviderKind.anthropic.isSubscription)
        let reopened = NativeModelConnectionStore(preferences: preferences, vault: vault)
        await reopened.load()
        XCTAssertEqual(try reopened.configuration().apiKey, "synthetic-anthropic-key")
        try await reopened.save(kind: .anthropic, baseURL: "https://api.anthropic.com/v1",
                                modelID: "fixture-model", apiKeyUpdate: .remove)
        XCTAssertThrowsError(try reopened.configuration()) { error in
            XCTAssertEqual(error as? NativeModelConnectionError, .authentication)
        }
    }
    func testLegacyCustomProviderIDAndEndpointSurviveNewKind() async throws {
        let preferences = MemoryModelPreferences(), vault = KeychainNativeModelCredentialVault(backend: MemoryModelKeychain())
        let store = NativeModelConnectionStore(preferences: preferences, vault: vault)
        await store.load()
        try await store.save(kind: .custom, baseURL: "http://localhost:8000/v1", modelID: "fixture-model",
                             apiKeyUpdate: .unchanged)
        let before = try XCTUnwrap(preferences.data)
        let reopened = NativeModelConnectionStore(preferences: preferences, vault: vault)
        await reopened.load()
        XCTAssertEqual(try reopened.configuration().provider.providerId, "custom")
        XCTAssertEqual(try reopened.configuration().provider.baseUrl, "http://localhost:8000/v1")
        XCTAssertEqual(preferences.data, before)
    }
    func testFailedPreferenceWriteRestoresCredentialAndLeavesCurrentSnapshot() async throws {
        let preferences = MemoryModelPreferences(), vault = KeychainNativeModelCredentialVault(backend: MemoryModelKeychain())
        let store = NativeModelConnectionStore(preferences: preferences, vault: vault)
        await store.load()
        let endpoint = "http://127.0.0.1:8000/v1"
        try await store.save(kind: .llamacpp, baseURL: endpoint, modelID: "first", apiKeyUpdate: .replace("old-key"))
        preferences.refusesWrite = true
        do {
            try await store.save(kind: .llamacpp, baseURL: endpoint, modelID: "second", apiKeyUpdate: .replace("new-key"))
            XCTFail("Expected preference refusal")
        } catch { XCTAssertEqual(error as? NativeModelConnectionError, .preferencesUnavailable) }
        XCTAssertEqual(try store.configuration().provider.modelId, "first")
        XCTAssertEqual(try store.configuration().apiKey, "old-key")
        let stored = try await vault.load(kind: .llamacpp, endpoint: endpoint)
        XCTAssertEqual(stored, "old-key")
    }
    func testCorruptPreferencesFailSafelyAndBoundedMetadata() async throws {
        let preferences = MemoryModelPreferences()
        preferences.data = Data(repeating: 65, count: 16_385)
        let store = NativeModelConnectionStore(preferences: preferences, vault: KeychainNativeModelCredentialVault(backend: MemoryModelKeychain()))
        await store.load()
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.errorMessage, NativeModelConnectionError.preferencesUnavailable.localizedDescription)
        XCTAssertThrowsError(try store.configuration())
        do { try await store.save(kind: .custom, baseURL: "http://127.0.0.1", modelID: "m\nmalformed", apiKeyUpdate: .unchanged); XCTFail() }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .invalidModel) }
        try await store.save(kind: .custom, baseURL: "http://127.0.0.1", modelID: "recovery", apiKeyUpdate: .remove)
        XCTAssertEqual(try store.configuration().provider.modelId, "recovery")
    }
    func testWrongTypeUserDefaultsCannotSilentlyUseDefaultModel() async throws {
        let suite = "fusion-model-preferences-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for value: Any in ["corrupt", ["unexpected": "dictionary"], 42, ["array"]] {
            defaults.set(value, forKey: UserDefaultsNativeModelPreferences.key)
            let store = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
                vault: KeychainNativeModelCredentialVault(backend: MemoryModelKeychain()))
            await store.load()
            XCTAssertThrowsError(try store.configuration()) { error in
                XCTAssertEqual(error as? NativeModelConnectionError, .preferencesUnavailable)
            }
        }
        defaults.removeObject(forKey: UserDefaultsNativeModelPreferences.key)
        let fresh = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
            vault: KeychainNativeModelCredentialVault(backend: MemoryModelKeychain()))
        await fresh.load()
        XCTAssertEqual(try fresh.configuration().provider, .developerDefault)
    }
    func testExplicitRemoveRecoversMalformedKeyWithoutSendingIt() async throws {
        let preferences = MemoryModelPreferences(), backend = MemoryModelKeychain()
        let vault = KeychainNativeModelCredentialVault(backend: backend)
        let store = NativeModelConnectionStore(preferences: preferences, vault: vault)
        await store.load()
        let endpoint = "http://127.0.0.1:8000"
        try await store.save(kind: .custom, baseURL: endpoint, modelID: "m", apiKeyUpdate: .replace("fixture-key"))
        backend.corruptAll()
        let reopened = NativeModelConnectionStore(preferences: preferences, vault: vault)
        await reopened.load()
        XCTAssertThrowsError(try reopened.configuration())
        try await reopened.save(kind: .custom, baseURL: endpoint, modelID: "m", apiKeyUpdate: .remove)
        XCTAssertNil(try reopened.configuration().apiKey)
        XCTAssertTrue(backend.accounts.isEmpty)
    }
    func testKeychainServiceIsSeparateNonSynchronizingAndPartitioned() async throws {
        let backend = SystemNativeModelKeychainBackend()
        let query = backend.query(account: "fixture")
        XCTAssertNotEqual(SystemNativeModelKeychainBackend.service, SystemNativeKeychainBackend.service)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, false)
        XCTAssertNil(query[kSecAttrAccessGroup as String])
        XCTAssertNil(query[kSecAttrAccessible as String])
        let memory = MemoryModelKeychain(), vault = KeychainNativeModelCredentialVault(backend: memory)
        try await vault.save("key", kind: .custom, endpoint: "http://localhost:80")
        let same = try await vault.load(kind: .custom, endpoint: "http://LOCALHOST/v1/")
        XCTAssertEqual(same, "key")
        let foreign = try await vault.load(kind: .litellm, endpoint: "http://localhost/v1")
        XCTAssertNil(foreign)
    }
}
