import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeChatGPTSelectionTests: XCTestCase {
    private func fixture() async throws -> (UserDefaults, NativeModelConnectionStore, NativeChatModelSelectionKey, NativeChatModelSelectionKey) {
        let suite = "fusion-chatgpt-selection-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: PerChatEmptyVault())
        await local.load()
        let owner = LocalProfileID()
        return (defaults, local, .init(ownerID: owner, threadID: UUID()), .init(ownerID: owner, threadID: UUID()))
    }

    private func seedV2(_ defaults: UserDefaults, a: NativeChatModelSelectionKey,
                        b: NativeChatModelSelectionKey) throws -> NativeChatModelChoices {
        let id = "Cafe\u{301}"
        let codex = NativeChatModelChoice(provider: .codex, endpoint: nil, modelID: id, reasoningEffort: "high")
        let local = NativeChatModelChoice(provider: .litellm, endpoint: "http://127.0.0.1:31031/v1",
                                          modelID: "local-model", manualContextLimit: 131_072,
                                          lastReportedContextLimit: 262_144)
        let choice = NativeChatModelChoices(provider: .codex, choices: ["codex": codex, "litellm": local],
                                            revision: UUID())
        let encoded = try JSONEncoder().encode(choice)
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var routes = try XCTUnwrap(payload["choices"] as? [String: [String: Any]])
        routes["codex"]?.removeValue(forKey: "codexConnection")
        payload["choices"] = routes
        let document: [String: Any] = ["version": 2, "defaults": payload,
            "owners": [a.owner: [a.thread: payload, b.thread: payload]]]
        defaults.set(try JSONSerialization.data(withJSONObject: document),
                     forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        return choice
    }

    func testExplicitChatGPTSelectionOnAnImportedChatWithoutPreferences() async throws {
        let (defaults, local, a, b) = try await fixture()
        _ = try seedV2(defaults, a: a, b: b)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        let registration = UUID()
        selection.bindChatGPTConnections(registered: { $0 == registration }, generation: { _ in nil })
        selection.load(local: local)
        let imported = NativeChatModelSelectionKey(ownerID: a.ownerID, threadID: UUID())
        let defaultChoice = selection.choices(for: nil)
        let sibling = selection.choices(for: b)
        XCTAssertNil(selection.choices(for: imported))
        let side = NativeChatModelSelectionKey(ownerID: a.ownerID, threadID: UUID(), isVolatile: true)
        selection.beginVolatileSelection(side, copying: imported)
        XCTAssertNil(selection.choices(for: side))
        try selection.selectCodexConnection(.chatGPTRegistration(registration), for: side)
        XCTAssertEqual(selection.codexConnection(for: side), .chatGPTRegistration(registration))
        XCTAssertNil(selection.choices(for: imported))
        selection.endVolatileSelection(side)

        try selection.selectCodexConnection(.chatGPTRegistration(registration), for: imported)
        XCTAssertEqual(selection.provider(for: imported), .codex)
        XCTAssertEqual(selection.codexConnection(for: imported), .chatGPTRegistration(registration))
        XCTAssertEqual(selection.choices(for: nil), defaultChoice)
        XCTAssertEqual(selection.choices(for: b), sibling)
    }

    func testSideChatModelSelectionDoesNotPersistOrChangeTheParent() async throws {
        let (defaults, local, a, b) = try await fixture()
        _ = try seedV2(defaults, a: a, b: b)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        let bytes = defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        let side = NativeChatModelSelectionKey(ownerID: a.ownerID, threadID: UUID(), isVolatile: true)
        selection.beginVolatileSelection(side, copying: a)
        XCTAssertEqual(selection.choices(for: side), selection.choices(for: a))

        try selection.selectProvider(.claude, for: side)
        try selection.updateCatalog([.init(id: "fixture-claude", displayName: "Fixture")],
            for: .claude, persistObservation: false)
        XCTAssertEqual(selection.provider(for: side), .claude)
        XCTAssertEqual(selection.provider(for: a), .codex)
        XCTAssertEqual(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), bytes)

        selection.endVolatileSelection(side)
        XCTAssertNil(selection.choices(for: side))
        XCTAssertThrowsError(try selection.selectProvider(.openai, for: side))
        XCTAssertEqual(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), bytes)
    }

    func testV2MigrationPreservesChoicesBytesAndRevisionsBeforePublishing() async throws {
        let (defaults, local, a, b) = try await fixture()
        let original = try seedV2(defaults, a: a, b: b)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        XCTAssertNil(selection.errorMessage)
        for key in [nil, a, b] as [NativeChatModelSelectionKey?] {
            let restored = try XCTUnwrap(selection.choices(for: key))
            XCTAssertEqual(restored.revision, original.revision)
            XCTAssertEqual(Data(try XCTUnwrap(restored.selected?.modelID).utf8), Data("Cafe\u{301}".utf8))
            XCTAssertEqual(restored.selected?.reasoningEffort, "high")
            XCTAssertEqual(restored.selected?.codexConnection, .managedCodex)
            XCTAssertEqual(restored.choices["litellm"]?.manualContextLimit, 131_072)
            XCTAssertEqual(restored.choices["litellm"]?.lastReportedContextLimit, 262_144)
        }
        let data = try XCTUnwrap(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(written["version"] as? Int, 4)
        let restored = NativeChatModelSelectionStore(defaults: defaults); restored.load(local: local)
        XCTAssertEqual(restored.choices(for: a), selection.choices(for: a))
    }

    func testMergedRegistrationPromotesEverySavedChatOnceAndKeepsOriginalModelBytesAndEffort() async throws {
        let (defaults, local, a, b) = try await fixture()
        _ = try seedV2(defaults, a: a, b: b)
        let admitted = UUID(), later = UUID(), generation = UUID()
        var active: UUID? = admitted
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.bindChatGPTConnections(registered: { $0 == active },
            generation: { $0 == active ? generation : nil },
            mergedRegistration: { active == admitted ? active : nil })
        selection.load(local: local)
        let before = [nil, a, b].compactMap { selection.choices(for: $0) }
        try selection.promoteManagedCodexChoices(to: admitted)
        for (index, key) in ([nil, a, b] as [NativeChatModelSelectionKey?]).enumerated() {
            let value = try XCTUnwrap(selection.choices(for: key))
            XCTAssertEqual(value.selected?.codexConnection, .chatGPTRegistration(admitted))
            XCTAssertEqual(Data(try XCTUnwrap(value.selected?.modelID).utf8), Data("Cafe\u{301}".utf8))
            XCTAssertEqual(value.selected?.reasoningEffort, "high")
            XCTAssertNotEqual(value.revision, before[index].revision)
        }
        let persisted = try XCTUnwrap(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        try selection.promoteManagedCodexChoices(to: admitted)
        XCTAssertEqual(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), persisted)
        active = later
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.bindChatGPTConnections(registered: { $0 == active },
            generation: { $0 == active ? generation : nil },
            mergedRegistration: { active == admitted ? active : nil })
        restored.load(local: local)
        for key in [nil, a, b] as [NativeChatModelSelectionKey?] {
            XCTAssertEqual(restored.effectiveCodexConnection(for: key), .chatGPTRegistration(admitted))
            XCTAssertFalse(restored.routeAvailable(for: key, local: local))
        }
    }

    func testConnectionSwitchIsPerChatAndCatalogsNeverPoolSameSlug() async throws {
        let (defaults, local, a, b) = try await fixture()
        _ = try seedV2(defaults, a: a, b: b)
        let registration = UUID(), generation = UUID()
        var liveGeneration = generation
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.bindChatGPTConnections(registered: { $0 == registration },
                                         generation: { $0 == registration ? liveGeneration : nil })
        selection.load(local: local)
        let before = try XCTUnwrap(selection.choices(for: a))
        let branch = try selection.prepareBranch(from: a)
        try selection.updateCatalog([.init(id: "same", displayName: "Managed",
                                           reasoningEfforts: [.init(effort: "high", description: "")])], for: .codex)
        try selection.selectCodexConnection(.chatGPTRegistration(registration), for: a)
        XCTAssertNotEqual(selection.choices(for: a)?.revision, before.revision)
        XCTAssertNil(selection.choice(for: a)?.modelID)
        XCTAssertNil(selection.reasoningEffort(for: a))
        XCTAssertEqual(selection.codexConnection(for: b), .managedCodex)
        XCTAssertEqual(selection.codexConnection(), .managedCodex)
        XCTAssertThrowsError(try selection.selectCodexConnection(.chatGPTRegistration(UUID()), for: b))
        XCTAssertThrowsError(try branch(UUID()))
        XCTAssertNil(selection.currentCatalog(for: .codex, local: local,
                                               codexConnection: .chatGPTRegistration(registration)))
        try selection.updateCatalog([.init(id: "same", displayName: "SIWC")], for: .codex,
                                    routeID: generation, codexConnection: .chatGPTRegistration(registration))
        XCTAssertEqual(selection.currentCatalog(for: .codex, local: local)?.first?.displayName, "Managed")
        XCTAssertEqual(selection.options(for: .codex, local: local, chat: a).first?.displayName, "SIWC")
        try selection.selectModel("same", local: local, chat: a)
        XCTAssertEqual(selection.codexConnection(for: a), .chatGPTRegistration(registration))
        XCTAssertThrowsError(try selection.setReasoningEffort("high", for: a))
        XCTAssertThrowsError(try selection.configuration(local: local, chat: a),
                             "Current managed runtime must not admit a saved SIWC choice")
        XCTAssertEqual(try selection.configuration(local: local, chat: a,
            admittedCodexConnection: .chatGPTRegistration(registration)).provider.modelId, "same")
        try selection.selectCodexConnection(.chatGPTRegistration(registration))
        let create = try selection.prepareNewChat(ownerID: a.ownerID)
        let newID = UUID(); try create(newID)
        XCTAssertEqual(selection.codexConnection(for: .init(ownerID: a.ownerID, threadID: newID)),
                       .chatGPTRegistration(registration))
        XCTAssertEqual(selection.codexConnection(for: b), .managedCodex)
        let clone = try selection.prepareBranch(from: a)
        let branchID = UUID(); try clone(branchID)
        XCTAssertEqual(selection.codexConnection(for: .init(ownerID: a.ownerID, threadID: branchID)),
                       .chatGPTRegistration(registration))
        liveGeneration = UUID()
        XCTAssertNil(selection.currentCatalog(for: .codex, local: local,
                                               codexConnection: .chatGPTRegistration(registration)))
        XCTAssertThrowsError(try selection.configuration(local: local, chat: a,
            admittedCodexConnection: .chatGPTRegistration(registration)))
        selection.setLoading(true, provider: .codex, codexConnection: .chatGPTRegistration(registration),
                             routeID: liveGeneration)
        selection.catalogFailed(.codex, message: "stale", codexConnection: .chatGPTRegistration(registration),
                                routeID: generation)
        selection.setLoading(false, provider: .codex, codexConnection: .chatGPTRegistration(registration),
                             routeID: generation)
        XCTAssertTrue(selection.loadingChatGPTRegistrations.contains(registration))
        XCTAssertTrue(selection.isCatalogLoading(for: .codex,
            codexConnection: .chatGPTRegistration(registration)))
        XCTAssertNil(selection.chatGPTCatalogErrors[registration])
        XCTAssertThrowsError(try selection.updateCatalog([.init(id: "same", displayName: "Late")],
            for: .codex, routeID: generation, codexConnection: .chatGPTRegistration(registration)))
        try selection.updateCatalog([.init(id: "same", displayName: "Current")], for: .codex,
                                    routeID: liveGeneration, codexConnection: .chatGPTRegistration(registration))
        XCTAssertEqual(selection.currentCatalog(for: .codex, local: local,
            codexConnection: .chatGPTRegistration(registration))?.first?.displayName, "Current")
        selection.catalogFailed(.codex, message: "current", codexConnection: .chatGPTRegistration(registration),
                                routeID: liveGeneration)
        XCTAssertEqual(selection.chatGPTCatalogErrors[registration], "current")
        XCTAssertEqual(selection.currentCatalogError(for: .codex, local: local,
            codexConnection: .chatGPTRegistration(registration)), "current")
        XCTAssertFalse(selection.loadingChatGPTRegistrations.contains(registration))
        let restarted = NativeChatModelSelectionStore(defaults: defaults); restarted.load(local: local)
        XCTAssertEqual(restarted.codexConnection(for: a), .chatGPTRegistration(registration))
        XCTAssertEqual(restarted.choice(for: a)?.modelID, "same")
        XCTAssertFalse(restarted.routeAvailable(for: a, local: local))
        XCTAssertThrowsError(try restarted.configuration(local: local, chat: a))
        XCTAssertEqual(restarted.codexConnection(for: b), .managedCodex)
    }

    func testAccountReasoningPersistsPerChatAndStaleGenerationCannotAuthorizeIt() async throws {
        let (defaults, local, a, b) = try await fixture()
        _ = try seedV2(defaults, a: a, b: b)
        let registration = UUID(), initialGeneration = UUID()
        var generation = initialGeneration
        let reference = NativeCodexConnectionReference.chatGPTRegistration(registration)
        let options: [NativeChatModelOption] = [.init(id: "same", displayName: "Account model",
            reasoningEfforts: ["low", "high"].map { .init(effort: $0, description: "Synthetic") },
            defaultReasoningEffort: "low")]
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.bindChatGPTConnections(registered: { $0 == registration }, generation: { _ in generation })
        selection.load(local: local)
        try selection.updateCatalog(options, for: .codex, routeID: generation, codexConnection: reference)
        for (key, effort) in [(a, "high"), (b, "low")] {
            try selection.selectCodexConnection(reference, for: key)
            try selection.selectModel("same", local: local, chat: key)
            try selection.setReasoningEffort(effort, for: key)
        }
        let captured = try selection.configuration(local: local, chat: a, admittedCodexConnection: reference)
        try selection.setReasoningEffort(nil, for: a)
        XCTAssertEqual(captured.reasoningEffort, "high")
        XCTAssertNil(selection.reasoningEffort(for: a))
        XCTAssertEqual(selection.reasoningEffort(for: b), "low")
        try selection.setReasoningEffort("high", for: a)
        let intent = ChatModelReasoningIntent(chatKey: a,
            revision: try XCTUnwrap(selection.choices(for: a)?.revision), modelID: "same",
            subscriptionConnectionID: "synthetic-ticket", codexConnection: .chatGPTRegistration(registration),
            catalogGeneration: generation)
        let intentCatalog = selection.currentCatalog(for: .codex, local: local,
            codexConnection: .chatGPTRegistration(registration))
        XCTAssertTrue(intent.isCurrent(chatKey: a, selection: selection,
            subscriptionConnectionID: "synthetic-ticket", catalogGeneration: generation, catalog: intentCatalog))
        XCTAssertFalse(intent.isCurrent(chatKey: b, selection: selection,
            subscriptionConnectionID: "synthetic-ticket", catalogGeneration: generation, catalog: intentCatalog))
        XCTAssertFalse(intent.isCurrent(chatKey: a, selection: selection,
            subscriptionConnectionID: "synthetic-ticket", catalogGeneration: UUID(), catalog: intentCatalog))

        let restarted = NativeChatModelSelectionStore(defaults: defaults)
        restarted.bindChatGPTConnections(registered: { $0 == registration }, generation: { _ in generation })
        restarted.load(local: local)
        XCTAssertEqual(restarted.reasoningEffort(for: a), "high")
        XCTAssertEqual(restarted.reasoningEffort(for: b), "low")
        XCTAssertEqual(restarted.codexConnection(for: a), reference)
        XCTAssertThrowsError(try restarted.configuration(local: local, chat: a, admittedCodexConnection: reference))
        try restarted.updateCatalog(options, for: .codex, routeID: generation, codexConnection: reference)
        XCTAssertEqual(try restarted.configuration(local: local, chat: a,
            admittedCodexConnection: reference).reasoningEffort, "high")
        generation = UUID()
        XCTAssertThrowsError(try restarted.setReasoningEffort("low", for: a))
        XCTAssertThrowsError(try restarted.configuration(local: local, chat: a, admittedCodexConnection: reference))
        XCTAssertThrowsError(try restarted.updateCatalog(options, for: .codex,
            routeID: initialGeneration, codexConnection: reference))
        try restarted.updateCatalog([.init(id: "same", displayName: "Managed same",
            reasoningEfforts: [.init(effort: "high", description: "Managed only")])], for: .codex)
        try restarted.updateCatalog([.init(id: "same", displayName: "Account changed",
            reasoningEfforts: [.init(effort: "low", description: "Available")])],
            for: .codex, routeID: generation, codexConnection: reference)
        XCTAssertThrowsError(try restarted.configuration(local: local, chat: a, admittedCodexConnection: reference))
        XCTAssertEqual(restarted.reasoningEffort(for: a), "high")
        XCTAssertEqual(try restarted.configuration(local: local, chat: b,
            admittedCodexConnection: reference).reasoningEffort, "low")
    }

    func testMalformedV3AndFailedMigrationStayUnavailable() async throws {
        let (defaults, local, a, b) = try await fixture()
        _ = try seedV2(defaults, a: a, b: b)
        let original = try XCTUnwrap(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        let foreign = Data("{\"version\":99,\"foreign\":true}".utf8)
        let failed = NativeChatModelSelectionStore(defaults: defaults, synchronize: {
            defaults.set(foreign, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
            return true
        })
        failed.load(local: local)
        XCTAssertNotNil(failed.errorMessage)
        XCTAssertNil(failed.choices(for: a))
        XCTAssertEqual(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), foreign)

        defaults.set(original, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        let good = NativeChatModelSelectionStore(defaults: defaults); good.load(local: local)
        let v3 = try XCTUnwrap(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        for malformed in ["missing", "unknown", "badUUID"] {
            var document = try XCTUnwrap(JSONSerialization.jsonObject(with: v3) as? [String: Any])
            var selected = try XCTUnwrap(document["defaults"] as? [String: Any])
            var routes = try XCTUnwrap(selected["choices"] as? [String: [String: Any]])
            var route = try XCTUnwrap(routes["codex"])
            switch malformed {
            case "missing": route.removeValue(forKey: "codexConnection")
            case "unknown": route["codexConnection"] = ["kind": "unknown"]
            default: route["codexConnection"] = ["kind": "chatGPTRegistration", "registrationID": "bad"]
            }
            routes["codex"] = route; selected["choices"] = routes; document["defaults"] = selected
            let bytes = try JSONSerialization.data(withJSONObject: document)
            defaults.set(bytes, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
            let rejected = NativeChatModelSelectionStore(defaults: defaults); rejected.load(local: local)
            XCTAssertNotNil(rejected.errorMessage)
            XCTAssertNil(rejected.choices(for: a))
            XCTAssertThrowsError(try rejected.configuration(local: local, chat: a))
            XCTAssertEqual(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), bytes)
        }
        XCTAssertEqual(good.codexConnection(for: a), .managedCodex)
    }
}
