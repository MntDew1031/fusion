import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeNamedModelChatRoutingTests: XCTestCase {
    func testCompletedKeyedReplyCountsOnlyForTheCredentialAndRouteUsed() async throws {
        let files = try ProjectDirectoryFixture()
        defer { try? files.remove() }
        let completed = Date(timeIntervalSince1970: 1_700_000_000)
        let usage = NativeModelUsageStore(rootURL: files.root, ownerID: LocalProfileID(),
            now: { completed }, namedConnections: true)
        await usage.load()
        let endpoint = "http://127.0.0.1:1234/v1"
        let option = NativeNamedModelOption(id: "synthetic-model", name: "Synthetic model")
        let revision = UUID()
        let record = NativeNamedModelConnection(id: UUID(), name: "Sample API", type: .openAICompatible,
            baseURL: endpoint, models: [option], selectedModelID: option.id, credentialRevision: revision)
        let persisted = RoutingNamedFile(.init(records: [record], defaultConnectionID: record.id, defaultModelID: option.id))
        let credentials = RoutingNamedKeys()
        await credentials.save("synthetic-first", for: .init(connectionID: record.id, endpoint: endpoint, revision: revision))
        let named = NativeNamedModelConnectionStore(persistence: persisted, vault: credentials)
        let models = NativeModelConnectionStore(named: named)
        await models.load()

        let dispatched = try models.namedConfiguration(connectionID: record.id, modelID: option.id, refreshNetwork: false)
        XCTAssertEqual(dispatched.apiKey, "synthetic-first")
        XCTAssertNil(usage.lastSuccessfulReply(for: record))
        usage.noteSuccessfulReply(provider: dispatched.provider)
        XCTAssertEqual(usage.lastSuccessfulReply(for: record), completed)

        try await named.edit(id: record.id, name: record.name, type: record.type, baseURL: endpoint,
            models: record.models, keyUpdate: .replace("synthetic-second"))
        let changed = try XCTUnwrap(named.connection(record.id))
        XCTAssertNil(usage.lastSuccessfulReply(for: changed))
        usage.noteSuccessfulReply(provider: dispatched.provider)
        XCTAssertNil(usage.lastSuccessfulReply(for: changed), "A late reply must not attest the new key")
        let dispatchWithNewKey = try models.namedConfiguration(connectionID: record.id, modelID: option.id, refreshNetwork: false)
        usage.noteSuccessfulReply(provider: dispatchWithNewKey.provider)
        usage.noteSuccessfulReply(provider: dispatched.provider)
        XCTAssertEqual(usage.lastSuccessfulReply(for: changed), completed)
        let encoded = try JSONEncoder().encode(dispatchWithNewKey.provider)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("synthetic-second"))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(try XCTUnwrap(changed.credentialRevision).uuidString))
    }

    func testThreadPinsAreIndependentAndLegacyPreferencesStayIntact() async throws {
        let suite = "FusionNamedChatProof-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = LocalProfileID()
        let keys = (0..<2).map { _ in NativeChatModelSelectionKey(ownerID: owner, threadID: UUID()) }
        let address = "http://127.0.0.1:1234/v1"
        let option = NativeNamedModelOption(id: "same", name: "Shared")
        let first = NativeNamedModelConnection(id: UUID(), name: "Cedar", type: .openAICompatible,
            baseURL: address, models: [option], selectedModelID: option.id, credentialRevision: UUID(),
            legacyKind: .custom, legacyEndpoint: address)
        let second = NativeNamedModelConnection(id: UUID(), name: "Juniper", type: .openAICompatible,
            baseURL: address, models: [option], selectedModelID: option.id, credentialRevision: UUID())
        let legacy = NativeChatModelChoice(provider: .custom, endpoint: address, modelID: option.id, manualContextLimit: 8_192)
        let previous = NativeChatModelChoices(provider: .custom, choices: ["custom": legacy])
        let oldBytes = try JSONEncoder().encode(LegacyChoices(defaults: previous,
            owners: [keys[0].owner: Dictionary(uniqueKeysWithValues: keys.map { ($0.thread, previous) })]))
        defaults.set(oldBytes, forKey: NativeChatModelSelectionStore.chatPreferencesKey)

        let state = NativeNamedModelDocument(records: [first, second], defaultConnectionID: first.id,
            defaultModelID: option.id, legacy: .init(chatChoices: oldBytes))
        let vault = RoutingNamedKeys()
        for (record, token) in [(first, "synthetic-c"), (second, "synthetic-j")] {
            let revision = try XCTUnwrap(record.credentialRevision)
            await vault.save(token, for: .init(connectionID: record.id, endpoint: address, revision: revision))
        }
        let store = NativeNamedModelConnectionStore(persistence: RoutingNamedFile(state), vault: vault)
        let local = NativeModelConnectionStore(named: store)
        await local.load()
        let selection = NativeChatModelSelectionStore(defaults: defaults, synchronize: { true })
        selection.load(local: local)
        XCTAssertNil(local.errorMessage)
        XCTAssertNil(selection.errorMessage)
        XCTAssertEqual(selection.choice(for: keys[0])?.connectionID, first.id)
        let imported = try selection.configuration(local: local, chat: keys[0])
        XCTAssertEqual(imported.contextCapacity?.limit, 8_192)
        XCTAssertEqual(imported.apiKey, "synthetic-c")

        let unpinned = NativeChatModelSelectionKey(ownerID: owner, threadID: UUID())
        XCTAssertNil(selection.choice(for: unpinned))
        try selection.selectNamedModel(connectionID: second.id, modelID: option.id, local: local, chat: unpinned)
        XCTAssertEqual(try selection.configuration(local: local, chat: unpinned).apiKey, "synthetic-j")
        XCTAssertEqual(selection.choice(for: nil)?.connectionID, first.id)

        try selection.selectNamedModel(connectionID: second.id, modelID: option.id, local: local, chat: keys[1])
        let chosen = try selection.configuration(local: local, chat: keys[1])
        XCTAssertEqual(chosen.provider.providerId, second.id.uuidString.lowercased())
        XCTAssertEqual(chosen.apiKey, "synthetic-j")
        XCTAssertEqual(try selection.configuration(local: local, chat: keys[0]).apiKey, "synthetic-c")
        var limited = option
        limited.limits = .init(context: 16_384, reply: 512)
        try await store.edit(id: second.id, name: second.name, type: second.type, baseURL: address, models: [limited])
        let adjusted = try selection.configuration(local: local, chat: keys[1])
        XCTAssertEqual(adjusted.contextCapacity?.limit, 16_384)
        XCTAssertEqual(adjusted.maximumTurnOutputTokens, 512)
        XCTAssertEqual(try selection.configuration(local: local, chat: keys[0]).contextCapacity?.limit, 8_192)
        try await store.setEnabled(false, for: second.id)
        XCTAssertThrowsError(try selection.configuration(local: local, chat: keys[1])) {
            XCTAssertEqual($0 as? NativeNamedModelRouteError, .disabled)
        }
        try await store.remove(second.id)
        XCTAssertThrowsError(try selection.configuration(local: local, chat: keys[1])) {
            XCTAssertEqual($0 as? NativeNamedModelRouteError, .missing)
        }
        XCTAssertEqual(selection.choice(for: keys[1])?.connectionID, second.id)
        XCTAssertEqual(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), oldBytes)
        XCTAssertNotNil(defaults.data(forKey: NativeChatModelSelectionStore.namedChatPreferencesKey))

        let newAddress = "http://127.0.0.1:1235/v1"
        try await store.edit(id: first.id, name: first.name, type: first.type, baseURL: newAddress,
                             models: [option], keyUpdate: .remove)
        XCTAssertThrowsError(try selection.configuration(local: local, chat: keys[0]))
        try selection.selectNamedModel(connectionID: first.id, modelID: option.id, local: local, chat: keys[0])
        XCTAssertNil(selection.choice(for: keys[0])?.manualContextLimit)
        XCTAssertNil(try selection.configuration(local: local, chat: keys[0]).apiKey)
    }

    private struct LegacyChoices: Codable {
        var version = 4
        let defaults: NativeChatModelChoices
        let owners: [String: [String: NativeChatModelChoices]]
    }
}

private actor RoutingNamedFile: NativeNamedModelPersisting {
    var value: NativeNamedModelDocument?
    init(_ value: NativeNamedModelDocument?) { self.value = value }
    func load() -> NativeNamedModelDocument? { value }
    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) -> Bool {
        guard value == prior else { return false }
        value = replacement
        return true
    }
}

private actor RoutingNamedKeys: NativeNamedModelCredentialVault {
    var values: [NativeNamedModelKeyScope: String] = [:]
    func load(_ scope: NativeNamedModelKeyScope) -> String? { values[scope] }
    func save(_ value: String?, for scope: NativeNamedModelKeyScope) { values[scope] = value }
}
