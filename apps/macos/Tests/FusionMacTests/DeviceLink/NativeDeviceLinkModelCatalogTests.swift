import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkModelCatalogTests: XCTestCase {
    func testNamedCatalogRoutesSameAddressAndModelByExactConnection() async throws {
        let suite = "FusionNamedPhoneModelCatalog-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let endpoint = "http://127.0.0.1:31079/v1"
        let legacyID = UUID()
        let secondID = UUID()
        let disabledID = UUID()
        let legacyRevision = UUID()
        let secondRevision = UUID()
        let model = NativeNamedModelOption(id: "fixture-model", name: "Shared model")
        let hidden = NativeNamedModelOption(id: "hidden-model", name: "Hidden model", isVisible: false)
        let legacy = NativeNamedModelConnection(id: legacyID, name: "Studio", type: .openAICompatible,
            baseURL: endpoint, models: [model, hidden], credentialRevision: legacyRevision,
            legacyKind: .custom, legacyEndpoint: endpoint)
        let second = NativeNamedModelConnection(id: secondID, name: "Testing", type: .openAICompatible,
            baseURL: endpoint, models: [model], credentialRevision: secondRevision)
        let disabled = NativeNamedModelConnection(id: disabledID, name: "Paused", type: .openAICompatible,
            baseURL: endpoint, isEnabled: false, models: [model])
        let persistence = CatalogNamedPersistence(.init(records: [legacy, second, disabled]))
        let vault = CatalogNamedVault([
            .init(connectionID: legacyID, endpoint: endpoint, revision: legacyRevision): "fixture-studio-key",
            .init(connectionID: secondID, endpoint: endpoint, revision: secondRevision): "fixture-testing-key",
        ])
        let named = NativeNamedModelConnectionStore(persistence: persistence, vault: vault)
        let local = NativeModelConnectionStore(preferences: UserDefaultsNativeModelPreferences(defaults: defaults),
            vault: CatalogEmptyVault(), named: named)
        await local.load()
        let choices = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        choices.load(local: local)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                 openBrowser: { _ in XCTFail("Unexpected browser launch"); return false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured },
                                                   openBrowser: { _ in XCTFail("Unexpected browser launch"); return false })
        let source = NativeDeviceLinkModelCatalogSource(selection: choices, local: local, codex: codex,
                                                        claude: claude, chatGPT: nil)
        let owner = LocalProfileID()
        let catalog = source.catalog(profile: owner)
        let legacyWireID = NativeDeviceLinkModelCatalogSource.id(profile: owner, provider: .custom,
                                                                scope: endpoint, modelID: model.id)
        let newWireID = NativeDeviceLinkModelCatalogSource.id(profile: owner, connection: second, modelID: model.id)
        XCTAssertEqual(Set(catalog.models.map(\.id)), [legacyWireID, newWireID])
        XCTAssertEqual(Set(catalog.models.map(\.name)), ["Studio · Shared model", "Testing · Shared model"])
        XCTAssertEqual(Set(catalog.models.map(\.provider)), ["custom"])
        let body = NativeDeviceLinkBody.models(requestId: "fixture-request", models: catalog.models, defaultModelId: catalog.defaultModelID)
        let bytes = try Data(body.json().utf8)
        XCTAssertEqual(try NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(bytes)), body)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture-studio-key"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(endpoint))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(secondID.uuidString.lowercased()))

        let first = try source.resolve(legacyWireID, profile: owner, refreshNetwork: false).configuration
        let duplicate = try source.resolve(newWireID, profile: owner, refreshNetwork: false).configuration
        XCTAssertEqual(first.provider.providerId, legacyID.uuidString.lowercased())
        XCTAssertEqual(duplicate.provider.providerId, secondID.uuidString.lowercased())
        XCTAssertEqual(first.provider.modelId, duplicate.provider.modelId)
        XCTAssertEqual(first.provider.baseUrl, duplicate.provider.baseUrl)
        XCTAssertEqual(first.apiKey, "fixture-studio-key")
        XCTAssertEqual(duplicate.apiKey, "fixture-testing-key")
        XCTAssertTrue(source.offers(duplicate, profile: owner))
        let otherServer = NativeLocalModelProvider(kind: .custom, providerId: duplicate.provider.providerId,
            modelId: model.id, baseUrl: "http://127.0.0.1:31080/v1")
        XCTAssertFalse(source.offers(NativeModelConfiguration(provider: otherServer), profile: owner))
        XCTAssertThrowsError(try source.resolve(newWireID, profile: LocalProfileID(), refreshNetwork: false))
        let disabledWireID = NativeDeviceLinkModelCatalogSource.id(profile: owner, connection: disabled,
                                                                  modelID: model.id)
        XCTAssertThrowsError(try source.resolve(disabledWireID, profile: owner, refreshNetwork: false)) {
            XCTAssertEqual(($0 as? NativePhoneRunAdmissionError)?.reason, .modelUnavailable)
        }
        try choices.selectNamedModel(connectionID: secondID, modelID: model.id, local: local)
        XCTAssertEqual(source.catalog(profile: owner).defaultModelID, newWireID)
        try await named.edit(id: secondID, name: second.name, type: second.type, baseURL: otherServer.baseUrl,
                             models: [model], keyUpdate: .remove)
        let changed = source.catalog(profile: owner)
        XCTAssertNil(changed.defaultModelID)
        XCTAssertFalse(changed.models.map(\.id).contains(newWireID))
        XCTAssertThrowsError(try source.resolve(newWireID, profile: owner, refreshNetwork: false))
        let updatedID = try XCTUnwrap(changed.models.first { $0.name == "Testing · Shared model" }).id
        XCTAssertEqual(try source.resolve(updatedID, profile: owner, refreshNetwork: false).configuration.provider.baseUrl,
                       otherServer.baseUrl)

        try await named.edit(id: secondID, name: second.name, type: .anthropicCompatible, baseURL: otherServer.baseUrl,
                             models: [model], keyUpdate: .remove)
        XCTAssertThrowsError(try source.resolve(updatedID, profile: owner, refreshNetwork: false))
    }

    func testNamedWireIdentityUsesExactModelBytes() {
        let owner = LocalProfileID()
        let connection = NativeNamedModelConnection(id: UUID(), name: "Desk", type: .openAICompatible,
                                                    baseURL: "http://127.0.0.1:31079/v1")
        let composed = "fixture-\u{00e9}"
        let decomposed = "fixture-e\u{0301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(
            NativeDeviceLinkModelCatalogSource.id(profile: owner, connection: connection, modelID: composed),
            NativeDeviceLinkModelCatalogSource.id(profile: owner, connection: connection, modelID: decomposed)
        )
    }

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

private actor CatalogNamedPersistence: NativeNamedModelPersisting {
    private var document: NativeNamedModelDocument?

    init(_ document: NativeNamedModelDocument) { self.document = document }

    func load() -> NativeNamedModelDocument? { document }

    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) -> Bool {
        guard document == prior else { return false }
        document = replacement
        return true
    }
}

private actor CatalogNamedVault: NativeNamedModelCredentialVault {
    private var keys: [NativeNamedModelKeyScope: String]

    init(_ keys: [NativeNamedModelKeyScope: String]) { self.keys = keys }

    func load(_ scope: NativeNamedModelKeyScope) -> String? { keys[scope] }

    func save(_ value: String?, for scope: NativeNamedModelKeyScope) { keys[scope] = value }
}
