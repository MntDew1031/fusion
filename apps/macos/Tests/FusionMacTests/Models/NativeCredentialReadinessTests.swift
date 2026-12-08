import XCTest
@testable import FusionMac

@MainActor final class NativeCredentialReadinessTests: XCTestCase {
    func testPendingKeyAllowsSubscriptionSelectionButNeverUnauthenticatedLocalUse() async throws {
        let vault = ReadinessVault(), catalog = ReadinessCatalog()
        let store = NativeModelConnectionStore(preferences: ReadinessPreferences(), vault: vault, catalog: catalog)
        let loading = Task { await store.load() }
        defer { Task { await vault.release() } }
        for _ in 0..<1000 {
            if await vault.waiting { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let waiting = await vault.waiting
        XCTAssertTrue(waiting)
        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.pendingCredentials, [.ollama])
        await store.load() // Shared windows must not start a second vault read.
        XCTAssertThrowsError(try store.configuration()) { XCTAssertEqual($0 as? NativeModelConnectionError, .credentialPending) }
        do {
            _ = try await store.models(kind: .ollama, baseURL: store.connections[0].baseURL, apiKeyUpdate: .unchanged)
            XCTFail("Pending key must not discover models")
        } catch { XCTAssertEqual(error as? NativeModelConnectionError, .credentialPending) }
        do {
            try await store.save(kind: .ollama, baseURL: "http://127.0.0.1:11435", modelID: "replacement", apiKeyUpdate: .replace("new-key"))
            XCTFail("Pending hydration must exclude same-kind replacement")
        } catch { XCTAssertEqual(error as? NativeModelConnectionError, .credentialPending) }
        let suite = "credential-readiness-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: store)
        for provider in [NativeLocalProviderKind.codex, .claude] {
            try selection.updateCatalog([.init(id: "fixture-model", displayName: "Fixture")], for: provider)
            try selection.selectProvider(provider)
            let configuration = try selection.configuration(local: store)
            XCTAssertEqual(configuration.provider.kind, provider)
            XCTAssertNil(configuration.apiKey)
        }
        // Local model metadata can change without authorizing inference or
        // changing the endpoint being hydrated.
        try await store.selectModel("renamed-model", for: .ollama)
        let requestsBeforeRelease = await catalog.calls
        XCTAssertEqual(requestsBeforeRelease, 0)
        await vault.release()
        await loading.value
        XCTAssertTrue(store.pendingCredentials.isEmpty)
        XCTAssertEqual(try store.configuration().apiKey, "fixture-key")
        XCTAssertEqual(try store.configuration().provider.modelId, "renamed-model")
        _ = try await store.models(kind: .ollama, baseURL: store.connections[0].baseURL, apiKeyUpdate: .unchanged)
        let reads = await vault.reads, observedKey = await catalog.observedKey
        XCTAssertEqual(reads, 1, "Discovery must reuse the confirmed exact-endpoint key")
        XCTAssertEqual(observedKey, "fixture-key")
    }
}

@MainActor private struct ReadinessPreferences: NativeModelPreferences {
    func read() throws -> Data? { nil }
    func write(_ value: Data) throws {}
}
private actor ReadinessVault: NativeModelCredentialVault {
    var reads = 0
    private var continuation: CheckedContinuation<String?, Never>?
    var waiting: Bool { continuation != nil }
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? {
        reads += 1
        return await withCheckedContinuation { continuation = $0 }
    }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws { XCTFail("Unexpected save") }
    func release() { continuation?.resume(returning: "fixture-key"); continuation = nil }
}
private actor ReadinessCatalog: NativeModelCatalog {
    var calls = 0
    var observedKey: String?
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        calls += 1; observedKey = apiKey; return ["renamed-model"]
    }
}
