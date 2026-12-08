import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeChatOutputAllowanceSelectionTests: XCTestCase {
    func testCatalogOutputCeilingSurvivesEphemeralConfiguration() async throws {
        let f = try await fixture()
        try f.selection.updateCatalog([.init(id: "model-a", displayName: "Model",
            providerMaximumOutputTokens: 4_096)], for: .litellm,
            routeID: f.local.catalogRouteID(for: .litellm))
        let configuration = try f.selection.configuration(local: f.local)
        XCTAssertEqual(configuration.providerMaximumOutputTokens, 4_096)
        let resolution = try NativeChatContextBudgetPolicy.resolve(
            .init(limit: 131_072, provenance: .manual), purpose: .conversation,
            providerMaximumOutputTokens: configuration.providerMaximumOutputTokens)
        XCTAssertEqual(resolution.maximumOutputTokens, 4_096)
    }

    func testLegacyMigrationPreservesIdentitiesAndAbsentAllowanceRemainsDefault() async throws {
        for version in [2, 3] {
            let f = try await fixture()
            let revision = UUID()
            let data = try legacyDocument(f, version: version, revision: revision, allowance: NSNull())
            f.defaults.set(data, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
            let restored = NativeChatModelSelectionStore(defaults: f.defaults)
            restored.load(local: f.local)
            XCTAssertNil(restored.errorMessage)
            for key in [nil, f.key(f.a), f.key(f.b)] as [NativeChatModelSelectionKey?] {
                let choices = try XCTUnwrap(restored.choices(for: key))
                XCTAssertEqual(choices.revision, revision)
                XCTAssertEqual(choices.provider, .litellm)
                XCTAssertEqual(Data(try XCTUnwrap(choices.selected?.modelID).utf8), Data("Cafe\u{301}".utf8))
                XCTAssertEqual(choices.selected?.manualContextLimit, 131_072)
                XCTAssertEqual(choices.selected?.lastReportedContextLimit, 262_144)
                XCTAssertNil(choices.selected?.maximumTurnOutputTokens)
                XCTAssertEqual(choices.choices["codex"]?.codexConnection, .managedCodex)
                XCTAssertEqual(choices.choices["codex"]?.reasoningEffort, "high")
                let configuration = try restored.configuration(local: f.local, chat: key)
                XCTAssertEqual(configuration.maximumTurnOutputTokens ?? NativeRuntimeGenerateRequest.defaultMaximumTurnOutputTokens, 32_768)
            }
            let saved = try savedObject(f.defaults)
            XCTAssertEqual(saved["version"] as? Int, 4)
            let owners = try XCTUnwrap(saved["owners"] as? [String: [String: Any]])
            XCTAssertEqual(Set(owners.keys), [f.key(f.a).owner])
            XCTAssertEqual(Set(try XCTUnwrap(owners[f.key(f.a).owner]).keys), [f.key(f.a).thread, f.key(f.b).thread])
            let again = NativeChatModelSelectionStore(defaults: f.defaults)
            again.load(local: f.local)
            XCTAssertEqual(again.choices(for: f.key(f.a)), restored.choices(for: f.key(f.a)))
        }
    }

    func testLegacyNonNullAllowanceIsRejectedWithoutSilentlyWideningOrRewritingIt() async throws {
        for version in [2, 3] {
            for subscription in [false, true] {
                let f = try await fixture()
                let seeded = try legacyDocument(f, version: version, revision: UUID(),
                    allowance: subscription ? nil : 2_048, subscriptionAllowance: subscription ? 2_048 : nil)
                var object = try XCTUnwrap(JSONSerialization.jsonObject(with: seeded) as? [String: Any])
                var defaultChoices = try XCTUnwrap(object["defaults"] as? [String: Any])
                var routes = try XCTUnwrap(defaultChoices["choices"] as? [String: [String: Any]])
                for name in Array(routes.keys) { routes[name]?.removeValue(forKey: "maximumTurnOutputTokens") }
                defaultChoices["choices"] = routes
                object["defaults"] = defaultChoices
                let bytes = try JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
                f.defaults.set(bytes, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
                let restored = NativeChatModelSelectionStore(defaults: f.defaults)
                restored.load(local: f.local)
                XCTAssertNotNil(restored.errorMessage)
                XCTAssertThrowsError(try restored.configuration(local: f.local, chat: f.key(f.a)))
                XCTAssertThrowsError(try restored.setOutputAllowance("2048", for: f.key(f.a)))
                XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), bytes)
            }
        }
    }

    func testMissingAllowanceMigratesToLegacyDefaultAndFailedMigrationPublishesNothing() async throws {
        for version in [2, 3] {
            let f = try await fixture()
            let original = try legacyDocument(f, version: version, revision: UUID())
            f.defaults.set(original, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
            let failed = NativeChatModelSelectionStore(defaults: f.defaults, synchronize: { false })
            failed.load(local: f.local)
            XCTAssertNotNil(failed.errorMessage)
            XCTAssertThrowsError(try failed.configuration(local: f.local, chat: f.key(f.a)))
            XCTAssertNil(failed.choices(for: f.key(f.a)))

            f.defaults.set(original, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
            let restored = NativeChatModelSelectionStore(defaults: f.defaults)
            restored.load(local: f.local)
            XCTAssertNil(restored.errorMessage)
            XCTAssertNil(restored.choice(for: f.key(f.a))?.maximumTurnOutputTokens)
            XCTAssertEqual(try restored.configuration(local: f.local, chat: f.key(f.a)).maximumTurnOutputTokens
                ?? NativeRuntimeGenerateRequest.defaultMaximumTurnOutputTokens, 32_768)
        }
    }

    func testAllowanceIsPerChatAndNewChatDefaultsRemainSeparateAcrossReload() async throws {
        let f = try await fixture()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        let sibling = f.selection.choices(for: b)
        let defaults = f.selection.choices(for: nil)
        try f.selection.setOutputAllowance("2048", for: a)
        let captured = try f.configuration(a)
        XCTAssertEqual(captured.maximumTurnOutputTokens, 2_048)
        XCTAssertEqual(f.selection.choices(for: b), sibling)
        XCTAssertEqual(f.selection.choices(for: nil), defaults)
        try f.selection.setOutputAllowance("4096", for: nil)
        let create = try f.selection.prepareNewChat(ownerID: f.library.ownerID)
        try f.selection.setOutputAllowance("8192", for: nil)
        let new = try await f.library.createThread(initializeSelection: create)
        XCTAssertEqual(try f.configuration(f.key(new.id)).maximumTurnOutputTokens, 4_096,
                       "New-chat preparation captures its own default")
        XCTAssertEqual(try f.configuration(a).maximumTurnOutputTokens, 2_048)
        XCTAssertEqual(f.selection.choices(for: b), sibling)
        try f.selection.setOutputAllowance("1024", for: a)
        XCTAssertEqual(captured.maximumTurnOutputTokens, 2_048)
        let restored = NativeChatModelSelectionStore(defaults: f.defaults)
        restored.load(local: f.local)
        XCTAssertEqual(try restored.configuration(local: f.local, chat: a).maximumTurnOutputTokens, 1_024)
        XCTAssertEqual(try restored.configuration(local: f.local).maximumTurnOutputTokens, 8_192)
        XCTAssertEqual(restored.choices(for: b), sibling)
        XCTAssertEqual(try savedObject(f.defaults)["version"] as? Int, 4)
    }

    func testBoundsBlankNoOpAndFailedSaveNeverPublishAnUnpersistedAllowance() async throws {
        let f = try await fixture()
        var mayFlush = true
        let selection = NativeChatModelSelectionStore(defaults: f.defaults, synchronize: { mayFlush && f.defaults.synchronize() })
        selection.load(local: f.local)
        try selection.initializeLibrary(f.library)
        let key = f.key(f.a)
        for amount in [64, 2_048, 65_536] {
            try selection.setOutputAllowance(String(amount), for: key)
            XCTAssertEqual(try selection.configuration(local: f.local, chat: key).maximumTurnOutputTokens, amount)
        }
        let choice = selection.choices(for: key)
        let bytes = f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        try selection.setOutputAllowance("65536", for: key)
        XCTAssertEqual(selection.choices(for: key), choice)
        XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), bytes)
        for invalid in ["63", "65537", "-1", "+2048", "1.5", "2_048", "٢٠٤٨", "2048x", "999999999999999999999999999999"] {
            XCTAssertThrowsError(try selection.setOutputAllowance(invalid, for: key), invalid)
            XCTAssertEqual(selection.choices(for: key), choice)
            XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), bytes)
        }
        try selection.setOutputAllowance(" \n", for: key)
        XCTAssertNil(selection.choice(for: key)?.maximumTurnOutputTokens)
        XCTAssertEqual(try selection.configuration(local: f.local, chat: key).maximumTurnOutputTokens
            ?? NativeRuntimeGenerateRequest.defaultMaximumTurnOutputTokens, 32_768)
        mayFlush = false
        XCTAssertThrowsError(try selection.setOutputAllowance("2048", for: key))
        XCTAssertThrowsError(try selection.configuration(local: f.local, chat: key))
    }

    func testChangedAllowanceInvalidatesBranchCaptureAndLocalModelRebindPreservesIt() async throws {
        let f = try await fixture()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        try f.selection.setOutputAllowance("2048", for: a)
        let clone = try f.selection.prepareBranch(from: a)
        let branchID = UUID()
        try clone(branchID)
        XCTAssertEqual(f.selection.choices(for: f.key(branchID)), f.selection.choices(for: a))
        let stale = try f.selection.prepareBranch(from: a)
        let revision = f.selection.choices(for: a)?.revision
        try f.selection.setOutputAllowance("1024", for: a)
        XCTAssertNotEqual(f.selection.choices(for: a)?.revision, revision)
        XCTAssertThrowsError(try stale(UUID()))
        try f.selection.updateCatalog([.init(id: "Cafe\u{301}", displayName: "Model")], for: .litellm,
            routeID: f.local.catalogRouteID(for: .litellm))
        try f.selection.selectModel("Cafe\u{301}", local: f.local, chat: a)
        XCTAssertEqual(try f.configuration(a).maximumTurnOutputTokens, 1_024)
        XCTAssertEqual(Data(try f.configuration(a).provider.modelId.utf8), Data("Cafe\u{301}".utf8))
        try await f.local.save(kind: .litellm, baseURL: "http://127.0.0.1:41031/v1", modelID: "replacement", apiKeyUpdate: .unchanged)
        XCTAssertThrowsError(try f.configuration(a))
        try f.selection.selectProvider(.litellm, for: a)
        XCTAssertEqual(try f.configuration(a).provider.baseUrl, "http://127.0.0.1:41031/v1")
        XCTAssertEqual(try f.configuration(a).maximumTurnOutputTokens, 1_024)
        XCTAssertEqual(f.selection.choice(for: f.key(branchID))?.maximumTurnOutputTokens, 2_048)
        XCTAssertNil(f.selection.choice(for: b)?.maximumTurnOutputTokens)
    }

    func testVersionFourInvalidAllowancesFailClosedWithoutOverwritingSavedBytes() async throws {
        for invalid in [63, 65_537, -1, 2_048.5, "2048", true] as [Any] {
            let f = try await fixture()
            let bytes = try legacyDocument(f, version: 4, revision: UUID(), allowance: invalid)
            f.defaults.set(bytes, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
            let restored = NativeChatModelSelectionStore(defaults: f.defaults)
            restored.load(local: f.local)
            XCTAssertNotNil(restored.errorMessage, String(describing: invalid))
            XCTAssertThrowsError(try restored.configuration(local: f.local, chat: f.key(f.a)))
            XCTAssertThrowsError(try restored.setOutputAllowance("2048", for: f.key(f.a)))
            XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), bytes)
        }
        let f = try await fixture()
        let bytes = try legacyDocument(f, version: 4, revision: UUID(), subscriptionAllowance: 2_048)
        f.defaults.set(bytes, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        let restored = NativeChatModelSelectionStore(defaults: f.defaults)
        restored.load(local: f.local)
        XCTAssertNotNil(restored.errorMessage, "An inactive subscription route cannot carry local-only intent")
        XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), bytes)
    }

    func testSubscriptionSetterRejectsAllowanceAndFrozen232ReaderRejectsNewEnvelope() async throws {
        let f = try await fixture()
        try f.selection.initializeLibrary(f.library)
        let key = f.key(f.a)
        try f.selection.updateCatalog([.init(id: "codex-a", displayName: "Codex")], for: .codex)
        try f.selection.selectProvider(.codex, for: key)
        try f.selection.selectModel("codex-a", local: f.local, chat: key)
        let before = f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        XCTAssertThrowsError(try f.selection.setOutputAllowance("2048", for: key))
        XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), before)
        XCTAssertNil(try f.configuration(key).maximumTurnOutputTokens)

        let legacy = try legacyDocument(f, version: 3, revision: UUID(), allowance: 2_048)
        let frozen = try Frozen232AllowanceReader.read(legacy)
        let frozenReencoded = try JSONEncoder().encode(frozen)
        XCTAssertFalse(String(decoding: frozenReencoded, as: UTF8.self).contains("maximumTurnOutputTokens"),
                       "Frozen232 ignores the unknown schema3 field; it cannot enforce its value")
        let current = try XCTUnwrap(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        XCTAssertThrowsError(try Frozen232AllowanceReader.read(current)) { error in
            XCTAssertEqual(error as? Frozen232AllowanceReader.Failure, .unsupportedVersion)
        }
    }

    private func fixture() async throws -> PerChatSelectionFixture {
        let f = try await PerChatSelectionFixture.make()
        let defaults = f.defaults
        addTeardownBlock {
            defaults.removeObject(forKey: NativeChatModelSelectionStore.chatPreferencesKey)
            defaults.removeObject(forKey: NativeChatModelSelectionStore.preferencesKey)
        }
        return f
    }

    private func savedObject(_ defaults: UserDefaults) throws -> [String: Any] {
        let bytes = try XCTUnwrap(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private func legacyDocument(_ f: PerChatSelectionFixture, version: Int, revision: UUID,
                                allowance: Any? = nil, subscriptionAllowance: Any? = nil) throws -> Data {
        var local: [String: Any] = ["provider": "litellm", "endpoint": "http://127.0.0.1:31031/v1",
            "modelID": "Cafe\u{301}", "manualContextLimit": 131_072, "lastReportedContextLimit": 262_144]
        if let allowance { local["maximumTurnOutputTokens"] = allowance }
        var codex: [String: Any] = ["provider": "codex", "modelID": "codex-a", "reasoningEffort": "high"]
        if version >= 3 { codex["codexConnection"] = ["kind": "managedCodex"] }
        if let subscriptionAllowance { codex["maximumTurnOutputTokens"] = subscriptionAllowance }
        let choices: [String: Any] = ["provider": "litellm", "revision": revision.uuidString,
            "choices": ["litellm": local, "codex": codex]]
        return try JSONSerialization.data(withJSONObject: ["version": version, "defaults": choices,
            "owners": [f.key(f.a).owner: [f.key(f.a).thread: choices, f.key(f.b).thread: choices]]], options: .sortedKeys)
    }
}

/// Frozen232 (5928e164) Codable field shapes and version gate, independent of the new reader.
/// This fixture proves the decode/version boundary, not execution of an old app binary.
private enum Frozen232AllowanceReader {
    enum Failure: Error, Equatable { case unsupportedVersion }
    struct Route: Codable {
        let provider: NativeLocalProviderKind
        let endpoint: String?
        let modelID: String?
        var manualContextLimit: Int?
        var lastReportedContextLimit: Int?
        var reasoningEffort: String? = nil
        var codexConnection: NativeCodexConnectionReference? = nil
    }
    struct Choices: Codable {
        var provider: NativeLocalProviderKind
        var choices: [String: Route]
        var revision = UUID()
    }
    struct Envelope: Codable {
        var version = 3
        var defaults: Choices
        var owners: [String: [String: Choices]] = [:]
    }
    static func read(_ data: Data) throws -> Envelope {
        let value = try JSONDecoder().decode(Envelope.self, from: data)
        guard value.version == 3 else { throw Failure.unsupportedVersion }
        return value
    }
}
