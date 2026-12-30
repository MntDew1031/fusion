import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor final class NativePerChatModelSelectionTests: XCTestCase {
    func testStoredLiteLLMAliasesKeepExactChoicesAcrossReload() async throws {
        let f = try await PerChatSelectionFixture.make(recovery: true)
        defer { f.remove() }
        let a = f.key(f.a), b = f.key(f.b)
        let legacy = "example-legacy-qwen3.8:27b"
        let alternate = "workbench/Fixture-Qwen3.8-27B"
        let ordinary = "local-gemma"
        let preferences = PerChatMemoryPreferences()
        let local = NativeModelConnectionStore(preferences: preferences, vault: PerChatEmptyVault())
        await local.load()
        try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
                             modelID: legacy, customContextLimit: 131_072, apiKeyUpdate: .unchanged)
        // The offline test host blocks cfprefsd. Use the store's sync seam
        // to check the private suite's serialized state in this process.
        let key = NativeChatModelSelectionStore.chatPreferencesKey
        let selection = NativeChatModelSelectionStore(defaults: f.defaults, synchronize: {
            f.defaults.data(forKey: key) != nil
        })
        selection.load(local: local)
        try selection.initializeLibrary(f.library)
        try selection.updateCatalog([legacy, alternate, ordinary].map { .init(id: $0, displayName: $0) },
                                    for: .litellm, routeID: local.catalogRouteID(for: .litellm))
        try selection.selectModel(legacy, local: local, chat: a)
        try selection.selectModel(alternate, local: local, chat: b)
        try selection.selectModel(ordinary, local: local)
        let saved = try XCTUnwrap(f.defaults.data(forKey: key))
        let snapshot = try XCTUnwrap(String(data: saved, encoding: .utf8))
        XCTAssertTrue(snapshot.contains(legacy))
        XCTAssertTrue(snapshot.contains("Fixture-Qwen3.8-27B"))
        XCTAssertTrue(snapshot.contains(ordinary))

        let reloadedLocal = NativeModelConnectionStore(preferences: preferences, vault: PerChatEmptyVault())
        await reloadedLocal.load()
        let restored = NativeChatModelSelectionStore(defaults: f.defaults)
        restored.load(local: reloadedLocal)
        XCTAssertEqual(reloadedLocal.connections.first { $0.kind == .litellm }?.modelID, legacy)
        XCTAssertEqual(try restored.configuration(local: reloadedLocal, chat: a).provider.modelId, legacy)
        XCTAssertEqual(try restored.configuration(local: reloadedLocal, chat: b).provider.modelId, alternate)
        XCTAssertEqual(try restored.configuration(local: reloadedLocal).provider.modelId, ordinary)
        XCTAssertEqual(f.defaults.data(forKey: key), saved)

        for model in [legacy, alternate, "qwen3.8:27b"] {
            XCTAssertEqual(NativeLiteLLMQwenFamily.matching(model), .qwen38, model)
        }
        for model in ["example-legacy-qwen4:35b", "example_Qwen4:35b", "qwen4"] {
            XCTAssertEqual(NativeLiteLLMQwenFamily.matching(model), .qwen4, model)
        }
        for model in [ordinary, "opaqueqwen4", "qwen3.80:27b", "qwen4:35b-copy"] {
            XCTAssertNil(NativeLiteLLMQwenFamily.matching(model), model)
        }
    }

    func testManualBranchUsesDefaultOnlyWhenSourceChoiceIsMissing() async throws {
        let fixture = try await PerChatSelectionFixture.make()
        try fixture.selection.initializeLibrary(fixture.library)
        let missing = fixture.key(UUID())
        let expected = try XCTUnwrap(fixture.selection.choices(for: nil))
        XCTAssertThrowsError(try fixture.selection.prepareBranch(from: missing))
        let initialize = try fixture.selection.prepareBranch(from: missing, allowDefault: true)
        let branch = fixture.key(UUID())
        try initialize(branch.threadID)
        XCTAssertEqual(fixture.selection.choices(for: branch), expected)
        XCTAssertNil(fixture.selection.choices(for: missing))

        let stale = try fixture.selection.prepareBranch(from: missing, allowDefault: true)
        try fixture.selection.prepareNewChat(ownerID: missing.ownerID)(missing.threadID)
        let refused = fixture.key(UUID())
        XCTAssertThrowsError(try stale(refused.threadID))
        XCTAssertNil(fixture.selection.choices(for: refused))
    }

    func testByteDistinctModelSelectionPersistsWithoutChangingSiblingOrCapturedRoute() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        let nfc = "Caf\u{e9}", nfd = "Cafe\u{301}"
        let catalog: (String) throws -> Void = { id in
            try f.selection.updateCatalog([
                .init(id: id, displayName: "Same visible name"),
                .init(id: "model-a", displayName: "Sibling's model"),
            ], for: .litellm, routeID: f.local.catalogRouteID(for: .litellm))
        }
        try catalog(nfc)
        try f.selection.selectModel(nfc, local: f.local, chat: a)
        let captured = try f.configuration(a), sibling = try f.configuration(b)
        let old = try XCTUnwrap(f.selection.choices(for: a))
        let branch = try f.selection.prepareBranch(from: a)
        let intent = ChatModelChoiceIntent(provider: .litellm, modelID: nfc,
            connection: f.local.connections.first { $0.kind == .litellm },
            routeID: f.local.catalogRouteID(for: .litellm), chatKey: a, selectionRevision: old.revision)
        try catalog(nfd)
        let rows = f.selection.options(for: .litellm, local: f.local, chat: a)
        XCTAssertEqual(rows.map(\.wireID), [Data(nfc.utf8), Data(nfd.utf8), Data("model-a".utf8)])
        XCTAssertNotEqual(rows[0], rows[1])
        try f.selection.selectModel(nfd, local: f.local, chat: a)
        XCTAssertNotEqual(f.selection.choices(for: a)?.revision, old.revision)
        XCTAssertFalse(intent.isCurrent(selection: f.selection, local: f.local))
        XCTAssertThrowsError(try branch(UUID()))
        XCTAssertEqual(Data(try f.configuration(a).provider.modelId.utf8), Data(nfd.utf8))
        XCTAssertEqual(Data(captured.provider.modelId.utf8), Data(nfc.utf8))
        XCTAssertEqual(try f.configuration(b).provider, sibling.provider)
        let updated = f.selection.choices(for: a)
        try f.selection.selectModel(nfd, local: f.local, chat: a)
        XCTAssertEqual(f.selection.choices(for: a), updated, "Exact byte reselection is a no-op")
        let restored = NativeChatModelSelectionStore(defaults: f.defaults); restored.load(local: f.local)
        XCTAssertEqual(Data(try restored.configuration(local: f.local, chat: a).provider.modelId.utf8), Data(nfd.utf8))
        try f.selection.setContextLimit("65536", for: a)
        try catalog(nfc)
        try f.selection.selectModel(nfc, local: f.local, chat: a)
        XCTAssertNil(f.selection.choice(for: a)?.manualContextLimit)
        XCTAssertEqual(f.selection.choice(for: b)?.manualContextLimit, 131_072)
    }

    func testSubscriptionModelAdmissionRequiresExactCatalogBytes() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), nfc = "Caf\u{e9}", nfd = "Cafe\u{301}"
        try f.selection.updateCatalog([.init(id: nfc, displayName: "Model")], for: .codex)
        try f.selection.selectProvider(.codex, for: a)
        try f.selection.selectModel(nfc, local: f.local, chat: a)
        try f.selection.updateCatalog([.init(id: nfd, displayName: "Model")], for: .codex)
        XCTAssertThrowsError(try f.configuration(a))
        try f.selection.selectModel(nfd, local: f.local, chat: a)
        XCTAssertEqual(Data(try f.configuration(a).provider.modelId.utf8), Data(nfd.utf8))
        XCTAssertThrowsError(try f.selection.updateCatalog([
            .init(id: nfc, displayName: "A"), .init(id: nfd, displayName: "B")], for: .codex))
    }

    func testCodexReasoningChoiceBelongsToChatAndCopiesToBranchOnly() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        let options: [NativeModelReasoningEffort] = [
            .init(effort: "low", description: "Fast"), .init(effort: "high", description: "Thorough")
        ]
        try f.selection.updateCatalog([.init(id: "codex-a", displayName: "Codex A", reasoningEfforts: options,
                                             defaultReasoningEffort: "low")], for: .codex)
        try f.selection.selectProvider(.codex, for: a)
        try f.selection.selectModel("codex-a", local: f.local, chat: a)
        try f.selection.setReasoningEffort("high", for: a)
        XCTAssertEqual(f.selection.reasoningEffort(for: a), "high")
        XCTAssertNil(f.selection.reasoningEffort(for: b))
        XCTAssertEqual(try f.configuration(a).reasoningEffort, "high")

        try f.selection.selectProvider(.codex)
        try f.selection.setReasoningEffort("low", for: nil)
        let created = try await f.library.createThread(initializeSelection: f.selection.prepareNewChat(ownerID: f.library.ownerID))
        XCTAssertEqual(f.selection.reasoningEffort(for: f.key(created.id)), "low")
        XCTAssertEqual(f.selection.reasoningEffort(for: a), "high")
        let branch = try f.selection.prepareBranch(from: a)
        let child = UUID(); try branch(child)
        XCTAssertEqual(f.selection.reasoningEffort(for: f.key(child)), "high")

        let restored = NativeChatModelSelectionStore(defaults: f.defaults)
        restored.load(local: f.local)
        XCTAssertEqual(restored.reasoningEffort(for: a), "high")
        XCTAssertEqual(restored.reasoningEffort(for: f.key(created.id)), "low")
        XCTAssertThrowsError(try restored.configuration(local: f.local, chat: a), "Saved choice is not catalog authority after restart")
        try restored.updateCatalog([.init(id: "codex-a", displayName: "Codex A", reasoningEfforts: options,
                                          defaultReasoningEffort: "low")], for: .codex)
        XCTAssertEqual(try restored.configuration(local: f.local, chat: a).reasoningEffort, "high")
    }

    func testClaudeReasoningIsIndependentOfCodexAndRequiresFreshMetadata() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        let high = NativeModelReasoningEffort(effort: "high", description: "")
        for (key, provider, model) in [(a, NativeLocalProviderKind.claude, "sonnet"), (b, .codex, "codex-a")] {
            try f.selection.updateCatalog([.init(id: model, displayName: model, reasoningEfforts: [high])], for: provider)
            try f.selection.selectProvider(provider, for: key)
            try f.selection.selectModel(model, local: f.local, chat: key)
            try f.selection.setReasoningEffort("high", for: key)
        }
        let captured = try f.configuration(a), sibling = try f.configuration(b)
        try f.selection.setReasoningEffort(nil, for: a)
        XCTAssertEqual(captured.reasoningEffort, "high")
        XCTAssertNil(try f.configuration(a).reasoningEffort)
        XCTAssertEqual(try f.configuration(b).reasoningEffort, sibling.reasoningEffort)
        try f.selection.setReasoningEffort("high", for: a)
        let restored = NativeChatModelSelectionStore(defaults: f.defaults); restored.load(local: f.local)
        XCTAssertEqual(restored.reasoningEffort(for: a), "high")
        XCTAssertThrowsError(try restored.configuration(local: f.local, chat: a))
        try restored.updateCatalog([.init(id: "sonnet", displayName: "Sonnet", reasoningEfforts: [])], for: .claude)
        XCTAssertThrowsError(try restored.configuration(local: f.local, chat: a))
        XCTAssertEqual(restored.reasoningEffort(for: a), "high")
        try restored.updateCatalog([.init(id: "sonnet", displayName: "Sonnet", reasoningEfforts: [high])], for: .claude)
        XCTAssertEqual(try restored.configuration(local: f.local, chat: a).reasoningEffort, "high")
    }

    func testClaudeResolutionRefreshPreservesChatChoicesReasoningAndCapturedRequest() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        let high = NativeModelReasoningEffort(effort: "high", description: "")
        func catalog(_ resolved: String) -> [NativeChatModelOption] {
            [.init(id: "opus", displayName: "Opus", reasoningEfforts: [high], reportedResolvedModelID: resolved),
             .init(id: "sonnet", displayName: "Sonnet", reasoningEfforts: [high], reportedResolvedModelID: "claude-sonnet-5-5")]
        }
        try f.selection.updateCatalog(catalog("claude-opus-5"), for: .claude)
        for (key, model) in [(a, "opus"), (b, "sonnet")] {
            try f.selection.selectProvider(.claude, for: key)
            try f.selection.selectModel(model, local: f.local, chat: key)
            try f.selection.setReasoningEffort("high", for: key)
        }
        let captured = try f.configuration(a), sibling = try f.configuration(b)
        let beforeA = f.selection.choices(for: a), beforeB = f.selection.choices(for: b)
        let beforePreferences = f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        try f.selection.updateCatalog(catalog("claude-opus-5-5"), for: .claude)
        XCTAssertEqual(f.selection.choices(for: a), beforeA)
        XCTAssertEqual(f.selection.choices(for: b), beforeB)
        XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), beforePreferences)
        XCTAssertEqual(try f.configuration(a).provider, captured.provider)
        XCTAssertEqual(try f.configuration(b).provider, sibling.provider)
        XCTAssertEqual(try f.configuration(a).reasoningEffort, "high")
        XCTAssertEqual(captured.provider.modelId, "opus")
        XCTAssertEqual(captured.reasoningEffort, "high")
        XCTAssertEqual(f.selection.options(for: .claude, local: f.local, chat: a).first?.reportedResolvedModelID,
                       "claude-opus-5-5")
    }

    func testUnavailableCodexReasoningIsPreservedAndNeverSilentlyDowngraded() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a)
        let high = NativeModelReasoningEffort(effort: "high", description: "Thorough")
        try f.selection.updateCatalog([.init(id: "codex-a", displayName: "Codex A", reasoningEfforts: [high])], for: .codex)
        try f.selection.selectProvider(.codex, for: a)
        try f.selection.selectModel("codex-a", local: f.local, chat: a)
        try f.selection.setReasoningEffort("high", for: a)
        try f.selection.updateCatalog([.init(id: "codex-a", displayName: "Codex A", reasoningEfforts: nil)], for: .codex)
        XCTAssertThrowsError(try f.configuration(a))
        XCTAssertEqual(f.selection.reasoningEffort(for: a), "high")
        XCTAssertThrowsError(try f.selection.setReasoningEffort("high", for: a))
        try f.selection.updateCatalog([.init(id: "codex-a", displayName: "Codex A", reasoningEfforts: [])], for: .codex)
        XCTAssertThrowsError(try f.configuration(a))
        try f.selection.setReasoningEffort(nil, for: a)
        XCTAssertNil(try f.configuration(a).reasoningEffort)
        XCTAssertThrowsError(try f.selection.setReasoningEffort("high", for: a))
        XCTAssertThrowsError(try f.selection.setReasoningEffort("high", for: f.key(f.b)))
    }

    func testChangingCodexModelClearsExplicitReasoningWithoutChangingSibling() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        let high = NativeModelReasoningEffort(effort: "high", description: "Thorough")
        try f.selection.updateCatalog([.init(id: "codex-a", displayName: "A", reasoningEfforts: [high]),
                                       .init(id: "codex-b", displayName: "B", reasoningEfforts: [high])], for: .codex)
        for key in [a, b] {
            try f.selection.selectProvider(.codex, for: key)
            try f.selection.selectModel("codex-a", local: f.local, chat: key)
            try f.selection.setReasoningEffort("high", for: key)
        }
        try f.selection.selectModel("codex-b", local: f.local, chat: a)
        XCTAssertNil(f.selection.reasoningEffort(for: a))
        XCTAssertEqual(f.selection.reasoningEffort(for: b), "high")
        try f.selection.selectModel("codex-a", local: f.local, chat: a)
        XCTAssertNil(f.selection.reasoningEffort(for: a))
    }

    func testReasoningEffortMatchesAdvertisedBytesExactly() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let key = f.key(f.a), nfc = "Caf\u{e9}", nfd = "Cafe\u{301}"
        try f.selection.updateCatalog([.init(id: "codex-a", displayName: "Codex A",
            reasoningEfforts: [.init(effort: nfc, description: "Fixture")])], for: .codex)
        try f.selection.selectProvider(.codex, for: key)
        try f.selection.selectModel("codex-a", local: f.local, chat: key)
        XCTAssertThrowsError(try f.selection.setReasoningEffort(nfd, for: key))
        try f.selection.setReasoningEffort(nfc, for: key)
        try f.selection.updateCatalog([.init(id: "codex-a", displayName: "Codex A",
            reasoningEfforts: [.init(effort: nfd, description: "Fixture")])], for: .codex)
        XCTAssertThrowsError(try f.configuration(key))
        XCTAssertEqual(Data(try XCTUnwrap(f.selection.reasoningEffort(for: key)).utf8), Data(nfc.utf8))
    }

    func testByteDistinctCodexModelChangeClearsExplicitReasoning() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let key = f.key(f.a), nfc = "Caf\u{e9}", nfd = "Cafe\u{301}"
        let high = NativeModelReasoningEffort(effort: "high", description: "Thorough")
        try f.selection.updateCatalog([.init(id: nfc, displayName: "Model", reasoningEfforts: [high])], for: .codex)
        try f.selection.selectProvider(.codex, for: key)
        try f.selection.selectModel(nfc, local: f.local, chat: key)
        try f.selection.setReasoningEffort("high", for: key)
        try f.selection.updateCatalog([.init(id: nfd, displayName: "Model", reasoningEfforts: [high])], for: .codex)
        try f.selection.selectModel(nfd, local: f.local, chat: key)
        XCTAssertNil(f.selection.reasoningEffort(for: key))
        XCTAssertEqual(Data(try f.configuration(key).provider.modelId.utf8), Data(nfd.utf8))
    }

    func testRestorationHydratesChatObservedBeforePreferencesLoad() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        try f.selection.selectProvider(.llamacpp, for: a) // Unconfigured remains identifiable.
        let restored = NativeChatModelSelectionStore(defaults: f.defaults)
        let changed = SelectionObservationProbe()
        withObservationTracking { XCTAssertNil(restored.choices(for: a)) } onChange: { changed.mark() }
        XCTAssertNil(restored.choices(for: b))
        restored.load(local: f.local)
        XCTAssertTrue(changed.changed)
        XCTAssertEqual(restored.choices(for: a), f.selection.choices(for: a))
        XCTAssertEqual(restored.provider(for: a), .llamacpp)
        XCTAssertThrowsError(try restored.configuration(local: f.local, chat: a))
        XCTAssertEqual(try restored.configuration(local: f.local, chat: b).provider, try f.configuration(b).provider)
        XCTAssertEqual(restored.choice(for: b)?.manualContextLimit, 131_072)
    }

    func testLegacyInitializationFreezesAllChatsOnceAndDefaultsOnlyAffectNewChats() async throws {
        let f = try await PerChatSelectionFixture.make()
        let before = f.library.threads
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        try f.selection.selectProvider(.ollama, for: a)
        try f.selection.selectProvider(.ollama)
        let c = try await f.library.createThread(initializeSelection: f.selection.prepareNewChat(ownerID: f.library.ownerID))
        try f.selection.initializeLibrary(f.library)
        XCTAssertEqual(try f.configuration(a).provider.kind, .ollama)
        XCTAssertEqual(try f.configuration(b).provider.kind, .litellm)
        XCTAssertEqual(try f.configuration(f.key(c.id)).provider.kind, .ollama)
        XCTAssertEqual(Array(f.library.threads.prefix(2)), before)
        XCTAssertEqual(f.local.selectedKind, .litellm)
        XCTAssertEqual(f.local.connections.first { $0.kind == .litellm }?.modelID, "model-a")
    }

    func testOwnerIsolationAndMissingEntryNeverFallBack() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let missing = NativeChatModelSelectionKey(ownerID: f.library.ownerID, threadID: UUID())
        XCTAssertThrowsError(try f.configuration(missing))
        XCTAssertThrowsError(try f.configuration(.init(ownerID: LocalProfileID(), threadID: f.a)))
        let late = try await f.library.createThread() // History restored without its preference.
        try f.selection.initializeLibrary(f.library)
        XCTAssertNil(f.selection.choice(for: f.key(late.id)))
        XCTAssertThrowsError(try f.configuration(f.key(late.id)))
        try f.selection.selectProvider(.ollama, for: f.key(late.id))
        XCTAssertEqual(try f.configuration(f.key(late.id)).provider.kind, .ollama)
    }

    func testChangingOneChatDoesNotInvalidateSiblingPreparationObservation() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        let changed = SelectionObservationProbe()
        withObservationTracking { _ = try? f.configuration(b) } onChange: { changed.mark() }
        try f.selection.selectProvider(.ollama, for: a)
        XCTAssertFalse(changed.changed)
        try f.selection.selectProvider(.ollama, for: b)
        XCTAssertTrue(changed.changed)
    }

    func testChangedEndpointBlocksOnlySavedReferenceAndCapturedRequestStaysExact() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        try f.selection.selectProvider(.ollama, for: b)
        let captured = try f.configuration(a)
        try await f.local.save(kind: .litellm, baseURL: "http://127.0.0.1:41031/v1", modelID: "replacement", apiKeyUpdate: .unchanged)
        XCTAssertFalse(f.selection.routeAvailable(for: a, local: f.local))
        XCTAssertThrowsError(try f.configuration(a))
        XCTAssertEqual(try f.configuration(b).provider.kind, .ollama)
        XCTAssertEqual(captured.provider.baseUrl, "http://127.0.0.1:31031/v1")
        XCTAssertEqual(captured.provider.modelId, "model-a")
        try f.selection.selectProvider(.litellm, for: a) // Explicit rebind, not catalog arrival.
        XCTAssertEqual(try f.configuration(a).provider.baseUrl, "http://127.0.0.1:41031/v1")
    }

    func testCatalogArrivalDoesNotMutateChoicesAndStaleModelOrContextIntentRefuses() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        let old = try XCTUnwrap(f.selection.choices(for: a))
        try f.selection.updateCatalog([.init(id: "model-a", displayName: "A"), .init(id: "model-b", displayName: "B")], for: .litellm, routeID: f.local.catalogRouteID(for: .litellm))
        XCTAssertEqual(f.selection.choices(for: a), old)
        let intent = ChatModelChoiceIntent(provider: .litellm, modelID: "model-b", connection: f.local.connections.first { $0.kind == .litellm }, routeID: f.local.catalogRouteID(for: .litellm), chatKey: a, selectionRevision: old.revision)
        let context = ChatModelContextIntent(chatKey: a, revision: old.revision)
        XCTAssertTrue(intent.isCurrent(selection: f.selection, local: f.local))
        XCTAssertFalse(context.isCurrent(chatKey: b, selection: f.selection))
        try f.selection.selectProvider(.ollama, for: a)
        try f.selection.selectProvider(.litellm, for: a)
        XCTAssertFalse(intent.isCurrent(selection: f.selection, local: f.local))
        XCTAssertFalse(context.isCurrent(chatKey: a, selection: f.selection))
        XCTAssertEqual(f.selection.choices(for: b), old)
    }

    func testContextSettingsBelongToOneChatAndReportedSnapshotIsNotRuntimeProof() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        try f.selection.setContextLimit("65536", for: a)
        XCTAssertEqual(try f.configuration(a).contextCapacity?.provenance, .manual)
        XCTAssertEqual(f.selection.choice(for: b)?.manualContextLimit, 131_072)
        try f.selection.updateCatalog([
            .init(id: "model-a", displayName: "A"),
            .init(id: "model-b", displayName: "B", contextAdvertisement: .advertised(262_144)),
        ], for: .litellm, routeID: f.local.catalogRouteID(for: .litellm))
        try f.selection.selectModel("model-b", local: f.local, chat: a)
        XCTAssertNil(f.selection.choice(for: a)?.manualContextLimit)
        XCTAssertEqual(f.selection.choice(for: a)?.lastReportedContextLimit, 262_144)
        let restored = NativeChatModelSelectionStore(defaults: f.defaults)
        restored.load(local: f.local)
        XCTAssertEqual(try restored.configuration(local: f.local, chat: a).contextCapacity?.provenance, .fallback)
        XCTAssertEqual(try f.configuration(b).provider.modelId, "model-a")
        XCTAssertThrowsError(try f.selection.setContextLimit("-10", for: a))
    }

    func testBranchCopiesCurrentNonsecretChoiceAndRejectsChangedOrCancelledSource() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let a = f.key(f.a)
        let clone = try f.selection.prepareBranch(from: a)
        let child = UUID(); try clone(child)
        XCTAssertEqual(f.selection.choices(for: f.key(child)), f.selection.choices(for: a))
        try f.selection.selectProvider(.ollama, for: f.key(child))
        XCTAssertEqual(try f.configuration(a).provider.kind, .litellm)
        let stale = try f.selection.prepareBranch(from: a)
        try f.selection.selectProvider(.ollama, for: a)
        XCTAssertThrowsError(try stale(UUID()))
        let cancelled = try f.selection.prepareBranch(from: a)
        let operation = Task { @MainActor in try cancelled(UUID()) }
        operation.cancel()
        do { try await operation.value; XCTFail("Cancelled publication admitted") } catch { XCTAssertTrue(error is CancellationError) }
        let json = try XCTUnwrap(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        let text = String(decoding: json, as: UTF8.self)
        for prohibited in ["apiKey", "credential", "grant", "workspace", "liveValidated"] { XCTAssertFalse(text.contains(prohibited)) }
    }

    func testFailedPreferenceFlushCannotBeClearedByNoOpProviderSelection() async throws {
        let f = try await PerChatSelectionFixture.make()
        var flushAllowed = true
        let selection = NativeChatModelSelectionStore(defaults: f.defaults, synchronize: { flushAllowed && f.defaults.synchronize() })
        selection.load(local: f.local); try selection.initializeLibrary(f.library)
        let a = f.key(f.a)
        flushAllowed = false
        XCTAssertThrowsError(try selection.selectProvider(.ollama, for: a))
        XCTAssertThrowsError(try selection.configuration(local: f.local, chat: a))
        XCTAssertThrowsError(try selection.selectProvider(.litellm, for: a))
        XCTAssertThrowsError(try selection.configuration(local: f.local, chat: a))
        flushAllowed = true
        try selection.selectProvider(.litellm, for: a)
        let restored = NativeChatModelSelectionStore(defaults: f.defaults); restored.load(local: f.local)
        XCTAssertEqual(try selection.configuration(local: f.local, chat: a).provider, try restored.configuration(local: f.local, chat: a).provider)
        XCTAssertEqual(restored.provider(for: a), .litellm)
    }

    func testCorruptV2IsNotOverwrittenAndInvalidReferencesAreRejected() async throws {
        let f = try await PerChatSelectionFixture.make()
        let invalid = Data("{broken".utf8)
        f.defaults.set(invalid, forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        let restored = NativeChatModelSelectionStore(defaults: f.defaults); restored.load(local: f.local)
        XCTAssertThrowsError(try restored.selectProvider(.litellm))
        XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), invalid)
        for endpoint in ["https://example.com/v1", "http://key:secret@127.0.0.1/v1", "http://127.0.0.1/v1?key=secret", "file:///tmp/model"] {
            XCTAssertThrowsError(try NativeChatModelChoice(provider: .litellm, endpoint: endpoint, modelID: "model-a").validate())
        }
        XCTAssertThrowsError(try NativeChatModelChoice(provider: .codex, endpoint: "http://127.0.0.1/v1", modelID: "model-a").validate())
    }
}

@MainActor final class PerChatSelectionFixture {
    let local: NativeModelConnectionStore
    let selection: NativeChatModelSelectionStore
    let defaults: UserDefaults
    let library: NativeChatLibraryService
    let a: UUID, b: UUID
    private let disk: ProjectDirectoryFixture?
    private init(local: NativeModelConnectionStore, selection: NativeChatModelSelectionStore, defaults: UserDefaults, library: NativeChatLibraryService, a: UUID, b: UUID, disk: ProjectDirectoryFixture?) {
        self.local = local; self.selection = selection; self.defaults = defaults; self.library = library; self.a = a; self.b = b; self.disk = disk
    }
    static func make(recovery: Bool = false, synchronize: (() -> Bool)? = nil) async throws -> PerChatSelectionFixture {
        let defaults = UserDefaults(suiteName: "FusionPerChat-" + UUID().uuidString)!
        let local = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: PerChatEmptyVault())
        await local.load()
        try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: "model-a", customContextLimit: 131_072, apiKeyUpdate: .unchanged)
        let selection = NativeChatModelSelectionStore(defaults: defaults, synchronize: synchronize); selection.load(local: local)
        let owner = LocalProfileID()
        let disk = recovery ? try ProjectDirectoryFixture() : nil
        let storage: any NativeChatThreadStoring
        if let disk { storage = NativeChatFolderThreadStorage(rootURL: disk.root, owner: owner) }
        else { storage = NativeChatThreadMemoryStorage() }
        let library = NativeChatLibraryService(ownerID: owner, profile: PerChatProfile(owner), storage: storage)
        await library.load()
        let a = try await library.createThread(), b = try await library.createThread()
        return .init(local: local, selection: selection, defaults: defaults, library: library, a: a.id, b: b.id, disk: disk)
    }
    func remove() { try? disk?.remove() }
    func key(_ id: UUID) -> NativeChatModelSelectionKey { .init(ownerID: library.ownerID, threadID: id) }
    func configuration(_ key: NativeChatModelSelectionKey) throws -> NativeModelConfiguration { try selection.configuration(local: local, chat: key) }
}

@MainActor final class PerChatMemoryPreferences: NativeModelPreferences {
    var value: Data?
    func read() throws -> Data? { value }
    func write(_ value: Data) throws { self.value = value }
}
struct PerChatEmptyVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
private actor PerChatProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try NativeChatMutationID(sequence: sequence)
    }
}
private final class SelectionObservationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var changed: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func mark() { lock.lock(); value = true; lock.unlock() }
}
