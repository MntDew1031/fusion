import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkModelCatalogTests: XCTestCase {
    func testCatalogUsesConfiguredPickerRowsAndRejectsRemovedModel() async throws {
        let suite = "FusionPhoneModelCatalog-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
                                               vault: CatalogEmptyVault())
        await local.load()
        let endpoint = "http://127.0.0.1:31079/v1"
        try await local.save(kind: .llamacpp, baseURL: endpoint, modelID: "fixture-a", apiKeyUpdate: .unchanged)
        let choices = NativeChatModelSelectionStore(defaults: defaults)
        choices.load(local: local)
        try choices.selectProvider(.llamacpp)
        let route = try XCTUnwrap(local.catalogRouteID(for: .llamacpp))
        let first = NativeChatModelOption(id: "fixture-a", displayName: "Fixture A")
        let second = NativeChatModelOption(id: "fixture-b", displayName: "Fixture B")
        try choices.updateCatalog([first, second, .init(id: "fixture-url", displayName: endpoint)],
                                  for: .llamacpp, routeID: route)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in XCTFail("Unexpected browser launch"); return false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                   openBrowser: { _ in XCTFail("Unexpected browser launch"); return false })
        let source = NativeDeviceLinkModelCatalogSource(selection: choices, local: local, codex: codex,
                                                        claude: claude, chatGPT: nil)
        let owner = LocalProfileID()
        let catalog = source.catalog(profile: owner)
        let relevant = catalog.models.filter { $0.provider == "llamacpp" }
        XCTAssertEqual(Set(relevant.map(\.name)), ["Fixture A", "Fixture B"])
        let selected = try XCTUnwrap(relevant.first { $0.name == "Fixture B" })
        XCTAssertEqual(catalog.defaultModelID, relevant.first { $0.name == "Fixture A" }?.id)
        XCTAssertEqual(selected.id.utf8.count, 49)
        XCTAssertTrue(selected.id.hasPrefix("fdlm1_"))
        XCTAssertFalse(selected.id.contains(second.id))
        XCTAssertEqual(source.catalog(profile: owner).models, catalog.models)
        XCTAssertFalse(source.catalog(profile: LocalProfileID()).models.contains { $0.id == selected.id })
        let configuration = try source.resolve(selected.id, profile: owner, refreshNetwork: false).configuration
        XCTAssertEqual(configuration.provider.modelId, second.id)
        XCTAssertEqual(configuration.provider.baseUrl, endpoint)
        XCTAssertEqual(choices.choice(for: nil)?.modelID, first.id)

        XCTAssertTrue(source.offers(configuration, profile: owner))
        let otherServer = NativeLocalModelProvider(kind: configuration.provider.kind, providerId: configuration.provider.providerId,
                                                   modelId: configuration.provider.modelId, baseUrl: "http://127.0.0.1:31080/v1")
        XCTAssertFalse(source.offers(NativeModelConfiguration(provider: otherServer), profile: owner))
        try choices.updateCatalog([first], for: .llamacpp, routeID: route)
        XCTAssertFalse(source.offers(configuration, profile: owner))
        XCTAssertThrowsError(try source.resolve(selected.id, profile: owner, refreshNetwork: false)) {
            XCTAssertEqual(($0 as? NativePhoneRunAdmissionError)?.reason, .modelUnavailable)
        }
    }
}

private struct CatalogEmptyVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        XCTFail("Unexpected fixture credential write")
    }
}
