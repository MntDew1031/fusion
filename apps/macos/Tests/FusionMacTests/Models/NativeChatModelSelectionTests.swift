import XCTest
@testable import FusionMac

@MainActor final class NativeChatModelSelectionTests: XCTestCase {
    private func fixture() async throws -> (NativeModelConnectionStore, NativeChatModelSelectionStore, UserDefaults) {
        let suiteName = "fusion-selection-test-\(UUID())"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let local = NativeModelConnectionStore(preferences: SelectionMemoryPreferences(), vault: SelectionEmptyVault())
        await local.load()
        try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: "example-legacy-qwen3.8:27b", apiKeyUpdate: .unchanged)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        return (local, selection, defaults)
    }
    func testNewChatCopiesLiveSameOwnerSourceWithoutChangingDefault() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let source = f.key(f.a)
        try f.selection.updateCatalog([
            .init(id: "model-a", displayName: "Default"),
            .init(id: "model-b", displayName: "Chat A")
        ], for: .litellm, routeID: f.local.catalogRouteID(for: .litellm))
        try f.selection.selectModel("model-b", local: f.local, chat: source)
        let defaultChoices = try XCTUnwrap(f.selection.choices(for: nil))
        let sourceChoices = try XCTUnwrap(f.selection.choices(for: source))
        let created = try await f.library.createThread(initializeSelection:
            f.selection.prepareNewChat(ownerID: f.library.ownerID, copying: source))
        XCTAssertEqual(f.selection.choices(for: f.key(created.id)), sourceChoices)
        XCTAssertEqual(f.selection.choices(for: nil), defaultChoices)
        XCTAssertNotEqual(sourceChoices, defaultChoices)
    }

    func testNewChatFallsBackToExactDefaultWhenCapturedSourceRouteDisappears() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let source = f.key(f.a)
        let defaultChoices = try XCTUnwrap(f.selection.choices(for: nil))
        try await f.local.save(kind: .custom, baseURL: "http://127.0.0.1:41031/v1",
                               modelID: "custom-a", apiKeyUpdate: .unchanged)
        try f.selection.selectProvider(.custom, for: source)
        XCTAssertTrue(f.selection.routeAvailable(for: source, local: f.local))
        XCTAssertNotEqual(f.selection.choices(for: source), defaultChoices)
        let create = try f.selection.prepareNewChat(ownerID: f.library.ownerID,
            copying: source)
        try await f.local.save(kind: .custom, baseURL: "http://127.0.0.1:41032/v1",
                               modelID: "custom-b", apiKeyUpdate: .unchanged)
        XCTAssertFalse(f.selection.routeAvailable(for: source, local: f.local))
        let created = try await f.library.createThread(initializeSelection: create)
        XCTAssertEqual(f.selection.choices(for: f.key(created.id)), defaultChoices)
        XCTAssertEqual(f.selection.choices(for: source)?.provider, .custom,
                       "Fallback must not rewrite the source chat")
    }

    func testNewChatIgnoresVolatileAndOtherOwnerSourceChoices() async throws {
        let f = try await PerChatSelectionFixture.make()
        let other = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        try f.selection.initializeLibrary(other.library)
        let ownSource = f.key(f.a)
        let otherSource = NativeChatModelSelectionKey(ownerID: other.library.ownerID, threadID: other.a)
        try f.selection.updateCatalog([
            .init(id: "model-a", displayName: "Default"),
            .init(id: "model-b", displayName: "Source")
        ], for: .litellm, routeID: f.local.catalogRouteID(for: .litellm))
        try f.selection.selectModel("model-b", local: f.local, chat: ownSource)
        try f.selection.selectModel("model-b", local: f.local, chat: otherSource)
        let volatile = NativeChatModelSelectionKey(ownerID: f.library.ownerID,
            threadID: UUID(), isVolatile: true)
        f.selection.beginVolatileSelection(volatile, copying: ownSource)
        defer { f.selection.endVolatileSelection(volatile) }
        let expected = try XCTUnwrap(f.selection.choices(for: nil))
        for source in [volatile, otherSource] {
            let created = try await f.library.createThread(initializeSelection:
                f.selection.prepareNewChat(ownerID: f.library.ownerID, copying: source))
            XCTAssertEqual(f.selection.choices(for: f.key(created.id)), expected)
        }
    }
    func testSeparateProviderAndRealModelIdentifiersSurviveRelaunch() async throws {
        let (local, selection, defaults) = try await fixture()
        XCTAssertEqual(selection.selectedProvider, .litellm)
        try selection.updateCatalog([.init(id: "vendor-id-a", displayName: "Friendly A"), .init(id: "vendor-id-b", displayName: "Friendly B")], for: .codex)
        try selection.updateCatalog([.init(id: "sonnet", displayName: "Sonnet alias")], for: .claude)
        try selection.selectProvider(.codex)
        try selection.selectModel("vendor-id-b", local: local)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "vendor-id-b")
        try selection.selectProvider(.claude)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "sonnet")
        try selection.selectProvider(.litellm)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "example-legacy-qwen3.8:27b")
        try selection.selectProvider(.codex)
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        XCTAssertEqual(restored.selectedProvider, .codex)
        XCTAssertEqual(restored.modelID(for: .codex, local: local), "vendor-id-b")
        XCTAssertEqual(restored.modelID(for: .claude, local: local), "sonnet")
        XCTAssertThrowsError(try restored.configuration(local: local), "Saved ID alone is not current account/catalog authority")
    }
    func testRefreshRemovingRememberedModelDoesNotSilentlySubstitute() async throws {
        let (local, selection, _) = try await fixture()
        try selection.updateCatalog([.init(id: "old", displayName: "Old")], for: .codex)
        try selection.selectProvider(.codex)
        try selection.updateCatalog([.init(id: "new", displayName: "New")], for: .codex)
        XCTAssertEqual(selection.modelID(for: .codex, local: local), "old")
        XCTAssertThrowsError(try selection.configuration(local: local))
        try selection.selectModel("new", local: local)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "new")
    }
    func testOldV2ChoiceWithoutReasoningFieldRestoresProviderDefault() async throws {
        let (local, selection, defaults) = try await fixture()
        try selection.updateCatalog([.init(id: "codex-a", displayName: "Codex A")], for: .codex)
        try selection.selectProvider(.codex)
        try selection.selectModel("codex-a", local: local)
        let saved = try XCTUnwrap(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("reasoningEffort"))
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        XCTAssertEqual(restored.modelID(for: .codex, local: local), "codex-a")
        XCTAssertNil(restored.reasoningEffort())
    }
    func testCurrentAccountCatalogOverridesCachedChoicesWithoutMountedPicker() async throws {
        let (local, selection, _) = try await fixture()
        try selection.updateCatalog([.init(id: "old-account-model", displayName: "Old account")], for: .codex)
        try selection.selectProvider(.codex)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "old-account-model")
        XCTAssertThrowsError(try selection.configuration(local: local, subscriptionModels: []))
        XCTAssertThrowsError(try selection.configuration(local: local,
            subscriptionModels: [.init(id: "new-account-model", displayName: "New account")]))
        XCTAssertEqual(selection.modelID(for: .codex, local: local), "old-account-model",
                       "Unavailable remembered choices are preserved, never silently replaced")
        let intent = ChatModelChoiceIntent(provider: .codex, modelID: "old-account-model", connection: nil,
            routeID: nil, subscriptionConnectionID: "account-A")
        XCTAssertTrue(intent.isCurrent(selection: selection, local: local, subscriptionConnectionID: "account-A"))
        XCTAssertFalse(intent.isCurrent(selection: selection, local: local, subscriptionConnectionID: "account-B"))
        XCTAssertFalse(intent.isCurrent(selection: selection, local: local, subscriptionConnectionID: nil))
    }

    func testRemovedLocalModelStaysSelectedButCannotSendUntilItReturns() async throws {
        let (local, selection, _) = try await fixture()
        let route = try XCTUnwrap(local.catalogRouteID(for: .litellm))
        let chosen = try XCTUnwrap(selection.modelID(for: .litellm, local: local))
        let initial = NativeChatModelOption(id: chosen, displayName: chosen)
        try selection.updateCatalog([initial], for: .litellm, routeID: route)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, chosen)

        for catalog in [[NativeChatModelOption(id: "replacement", displayName: "Replacement")], []] {
            try selection.updateCatalog(catalog, for: .litellm, routeID: route)
            XCTAssertEqual(selection.modelID(for: .litellm, local: local), chosen)
            XCTAssertEqual(selection.options(for: .litellm, local: local).first?.id, chosen)
            XCTAssertThrowsError(try selection.configuration(local: local)) { error in
                XCTAssertTrue(error.localizedDescription.contains("no longer listed"))
            }
        }

        selection.catalogFailed(.litellm, message: "Offline")
        XCTAssertThrowsError(try selection.configuration(local: local)) { error in
            XCTAssertTrue(error.localizedDescription.contains("no longer listed"))
        }

        try selection.updateCatalog([initial], for: .litellm, routeID: route)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, chosen)
    }

    func testCustomManualModelNeverListedCanSendAndSurvivesRelaunch() async throws {
        let (local, selection, defaults) = try await fixture()
        try await local.save(kind: .custom, baseURL: "http://127.0.0.1:41031/v1", modelID: "configured",
                             apiKeyUpdate: .unchanged)
        try selection.selectProvider(.custom)
        XCTAssertTrue(selection.isManualModel(for: nil, local: local), "The Settings model ID was entered manually")
        let route = try XCTUnwrap(local.catalogRouteID(for: .custom))
        try selection.updateCatalog([.init(id: "listed", displayName: "Listed")], for: .custom, routeID: route)
        try selection.selectManualModel("typed-only", local: local)
        XCTAssertTrue(selection.isManualModel(for: nil, local: local))
        XCTAssertFalse(selection.isUnavailableModel(for: nil, local: local))
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "typed-only")

        selection.catalogFailed(.custom, message: "Offline")
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "typed-only")
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        XCTAssertTrue(restored.isManualModel(for: nil, local: local))
        XCTAssertEqual(try restored.configuration(local: local).provider.modelId, "typed-only")
        XCTAssertThrowsError(try restored.selectManualModel("bad\nmodel", local: local))
        try restored.updateCatalog([.init(id: "listed", displayName: "Listed")], for: .custom, routeID: route)
        XCTAssertEqual(try restored.configuration(local: local).provider.modelId, "typed-only")
        try restored.selectProvider(.litellm)
        XCTAssertThrowsError(try restored.selectManualModel("typed-only", local: local))
    }

    func testCustomListedModelCannotBecomeManualAfterRemovalOrFailedRefresh() async throws {
        let (local, selection, defaults) = try await fixture()
        try await local.save(kind: .custom, baseURL: "http://127.0.0.1:41031/v1", modelID: "configured",
                             apiKeyUpdate: .unchanged)
        try selection.selectProvider(.custom)
        let route = try XCTUnwrap(local.catalogRouteID(for: .custom))
        try selection.updateCatalog([.init(id: "listed", displayName: "Listed")], for: .custom, routeID: route)
        try selection.selectModel("listed", local: local)
        try selection.updateCatalog([.init(id: "replacement", displayName: "Replacement")], for: .custom, routeID: route)
        XCTAssertTrue(selection.isUnavailableModel(for: nil, local: local))
        XCTAssertFalse(selection.isManualModel(for: nil, local: local))
        XCTAssertThrowsError(try selection.selectManualModel("listed", local: local))
        XCTAssertThrowsError(try selection.configuration(local: local)) { error in
            XCTAssertEqual(error as? NativeModelConnectionError, .modelNoLongerListed)
        }
        selection.catalogFailed(.custom, message: "Offline")
        XCTAssertTrue(selection.isUnavailableModel(for: nil, local: local))
        XCTAssertThrowsError(try selection.configuration(local: local))

        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        XCTAssertFalse(restored.isManualModel(for: nil, local: local))
        XCTAssertTrue(restored.isUnavailableModel(for: nil, local: local))
        XCTAssertThrowsError(try restored.configuration(local: local), "A removed model stays blocked before the next catalog check")
        try restored.updateCatalog([.init(id: "replacement", displayName: "Replacement")], for: .custom, routeID: route)
        XCTAssertTrue(restored.isUnavailableModel(for: nil, local: local))
        XCTAssertThrowsError(try restored.configuration(local: local))
    }

    func testCustomRemovedUnselectedModelCannotBeTypedAfterRelaunch() async throws {
        let (local, selection, defaults) = try await fixture()
        try await local.save(kind: .custom, baseURL: "http://127.0.0.1:41031/v1", modelID: "configured",
                             apiKeyUpdate: .unchanged)
        try selection.selectProvider(.custom)
        let route = try XCTUnwrap(local.catalogRouteID(for: .custom))
        try selection.updateCatalog([.init(id: "once-listed", displayName: "Once listed")],
                                    for: .custom, routeID: route)
        try selection.updateCatalog([], for: .custom, routeID: route)
        XCTAssertThrowsError(try selection.selectManualModel("once-listed", local: local))
        selection.catalogFailed(.custom, message: "Offline")
        XCTAssertThrowsError(try selection.selectManualModel("once-listed", local: local))

        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        XCTAssertThrowsError(try restored.selectManualModel("once-listed", local: local))
        try restored.selectManualModel("never-listed", local: local)
        XCTAssertEqual(try restored.configuration(local: local).provider.modelId, "never-listed")

        try restored.updateCatalog([.init(id: "once-listed", displayName: "Once listed")],
                                   for: .custom, routeID: route)
        try restored.selectModel("once-listed", local: local)
        XCTAssertFalse(restored.isUnavailableModel(for: nil, local: local))
        XCTAssertFalse(restored.isManualModel(for: nil, local: local))
        XCTAssertEqual(try restored.configuration(local: local).provider.modelId, "once-listed")
    }

    func testCustomManualEntryExplainsDisappearedExactIDWithoutChangingChoice() async throws {
        let (local, selection, _) = try await fixture()
        try await local.save(kind: .custom, baseURL: "http://127.0.0.1:41031/v1", modelID: "configured",
                             apiKeyUpdate: .unchanged)
        try selection.selectProvider(.custom)
        let route = try XCTUnwrap(local.catalogRouteID(for: .custom))
        try selection.updateCatalog([.init(id: "once-listed", displayName: "Once listed")],
                                    for: .custom, routeID: route)
        XCTAssertEqual(selection.customModelState(for: nil, local: local, typedID: "once-listed"), .listed)
        try selection.updateCatalog([], for: .custom, routeID: route)
        XCTAssertEqual(selection.customModelState(for: nil, local: local, typedID: "once-listed"), .unavailable)
        XCTAssertEqual(selection.customModelState(for: nil, local: local, typedID: "never-listed"), .manual)
        let staleIntent = ChatModelChoiceIntent(provider: .custom, modelID: "once-listed",
            connection: local.connections.first { $0.kind == .custom }, routeID: route, manualEntry: true)
        XCTAssertFalse(staleIntent.isCurrent(selection: selection, local: local))
        XCTAssertThrowsError(try selection.selectManualModel("once-listed", local: local)) {
            XCTAssertEqual($0 as? NativeModelConnectionError, .modelNoLongerListed)
        }
        XCTAssertEqual(selection.modelID(for: .custom, local: local), "configured")
        XCTAssertFalse(selection.options(for: .custom, local: local).contains { $0.id == "once-listed" })
    }

    func testCustomManualModelBecomesListedWhenCatalogReportsExactID() async throws {
        let (local, selection, defaults) = try await fixture()
        try await local.save(kind: .custom, baseURL: "http://127.0.0.1:41031/v1", modelID: "configured",
                             apiKeyUpdate: .unchanged)
        try selection.selectProvider(.custom)
        let route = try XCTUnwrap(local.catalogRouteID(for: .custom))
        let nfc = "Caf\u{e9}", nfd = "Cafe\u{301}"
        try selection.selectManualModel(nfc, local: local)
        try selection.updateCatalog([.init(id: nfd, displayName: nfd)], for: .custom, routeID: route)
        XCTAssertTrue(selection.isManualModel(for: nil, local: local), "Distinct UTF-8 IDs must stay distinct")
        try selection.updateCatalog([.init(id: nfc, displayName: nfc)], for: .custom, routeID: route)
        XCTAssertFalse(selection.isManualModel(for: nil, local: local))
        try selection.updateCatalog([], for: .custom, routeID: route)
        XCTAssertTrue(selection.isUnavailableModel(for: nil, local: local))
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        try restored.updateCatalog([], for: .custom, routeID: route)
        XCTAssertTrue(restored.isUnavailableModel(for: nil, local: local))
    }

    func testLocalModelChoicePreservesEndpointAndCredentialPartition() async throws {
        let (local, selection, _) = try await fixture()
        let original = try local.configuration(for: .litellm)
        try selection.updateCatalog([.init(id: "other-model", displayName: "Other")], for: .litellm, routeID: local.catalogRouteID(for: .litellm))
        try selection.selectModel("other-model", local: local)
        let next = try local.configuration(for: .litellm)
        XCTAssertEqual(next.provider.baseUrl, original.provider.baseUrl)
        XCTAssertEqual(next.apiKey, original.apiKey)
        try selection.selectProvider(.ollama)
        try selection.selectProvider(.litellm)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "other-model")
    }
    func testMalformedPreferencesAreVisibleAndRequireExplicitChoice() async throws {
        let (local, _, defaults) = try await fixture()
        defaults.set(Data(repeating: 0, count: 5000), forKey: NativeChatModelSelectionStore.preferencesKey)
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        XCTAssertNotNil(restored.errorMessage)
        XCTAssertThrowsError(try restored.configuration(local: local))
        try restored.selectProvider(.litellm)
        XCTAssertEqual(try restored.configuration(local: local).provider.kind, .litellm)
    }
    func testCatalogRejectsDuplicateIDsAndControlLabels() async throws {
        let (local, selection, _) = try await fixture()
        XCTAssertThrowsError(try selection.updateCatalog([.init(id: "a", displayName: "A"), .init(id: "a", displayName: "B")], for: .codex))
        XCTAssertThrowsError(try selection.updateCatalog([.init(id: "a", displayName: "Bad\nlabel")], for: .codex))
        let high = NativeModelReasoningEffort(effort: "high", description: "Thorough")
        XCTAssertThrowsError(try selection.updateCatalog([.init(id: "a", displayName: "A", reasoningEfforts: [high, high])], for: .codex))
        let oversizedEfforts = (0...32).map { NativeModelReasoningEffort(effort: "level-\($0)", description: "Level \($0)") }
        XCTAssertThrowsError(try selection.updateCatalog([.init(id: "a", displayName: "A", reasoningEfforts: oversizedEfforts)], for: .codex))
        XCTAssertThrowsError(try selection.updateCatalog([.init(id: "a", displayName: "A", reasoningEfforts: [high], defaultReasoningEffort: "low")], for: .codex))
        XCTAssertNoThrow(try selection.updateCatalog([.init(id: "a", displayName: "A", reasoningEfforts: [high])], for: .claude))
        XCTAssertThrowsError(try selection.updateCatalog([.init(id: "a", displayName: "A", reasoningEfforts: [high])], for: .litellm))
        XCTAssertThrowsError(try selection.updateCatalog([.init(id: "a", displayName: "A", defaultReasoningEffort: "high")], for: .claude))
        try selection.updateCatalog([.init(id: "a", displayName: "A", reasoningEfforts: nil, defaultReasoningEffort: "high")], for: .codex)
        XCTAssertEqual(selection.currentCatalog(for: .codex, local: local)?.first?.defaultReasoningEffort, "high")
        XCTAssertNotEqual(NativeChatModelOption(id: "a", displayName: "A", reasoningEfforts: [high]),
                          NativeChatModelOption(id: "a", displayName: "A", reasoningEfforts: []))
    }
    func testClaudeResolvedIDsRemainEphemeralMetadataForDistinctAliases() async throws {
        let (local, selection, defaults) = try await fixture()
        let catalog: [NativeChatModelOption] = [
            .init(id: "default", displayName: "Default", reportedResolvedModelID: "claude-opus-5-5"),
            .init(id: "opus", displayName: "Opus", reportedResolvedModelID: "claude-opus-5-5")
        ]
        try selection.updateCatalog(catalog, for: .claude)
        try selection.selectProvider(.claude)
        XCTAssertEqual(selection.options(for: .claude, local: local).map(\.id), ["default", "opus"])
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "default")
        try selection.selectModel("opus", local: local)
        XCTAssertEqual(try selection.configuration(local: local).provider.modelId, "opus")
        XCTAssertEqual(selection.modelID(for: .claude, local: local), "opus")
        let saved = try XCTUnwrap(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("claude-opus-5-5"))
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        let unlisted = try XCTUnwrap(restored.options(for: .claude, local: local).first)
        XCTAssertEqual(unlisted.id, "opus")
        XCTAssertNil(unlisted.reportedResolvedModelID)
    }
    func testResolvedIDCatalogAdmissionIsBoundedAndClaudeOnly() async throws {
        let (local, selection, _) = try await fixture()
        for malformed in ["", " claude-opus-5-5", "claude-opus-5-5\n", "claude\u{200D}opus",
                          String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try selection.updateCatalog([
                .init(id: "opus", displayName: "Opus", reportedResolvedModelID: malformed)
            ], for: .claude))
        }
        for provider in [NativeLocalProviderKind.codex, .litellm] {
            XCTAssertThrowsError(try selection.updateCatalog([
                .init(id: "model", displayName: "Model", reportedResolvedModelID: "claude-opus-5-5")
            ], for: provider, routeID: provider == .litellm ? local.catalogRouteID(for: .litellm) : nil))
            XCTAssertNoThrow(try selection.updateCatalog([.init(id: "model", displayName: "Model")],
                for: provider, routeID: provider == .litellm ? local.catalogRouteID(for: .litellm) : nil))
        }
        XCTAssertNotEqual(NativeChatModelOption(id: "opus", displayName: "Opus", reportedResolvedModelID: "Caf\u{e9}"),
                          NativeChatModelOption(id: "opus", displayName: "Opus", reportedResolvedModelID: "Cafe\u{301}"))
    }
    func testSubscriptionNeverBecomesLocalEndpointOrWireRequest() throws {
        for kind in [NativeLocalProviderKind.codex, .claude] {
            let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue, modelId: "model", baseUrl: "")
            let request = try NativeRuntimeGenerateRequest(prompt: "Hello", provider: provider, subscriptionConnectionID: UUID().uuidString)
            try NativeRuntimeWireCodec.preflight(request)
            XCTAssertThrowsError(try NativeRuntimeWireCodec.generate(request))
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Hello", provider: provider, apiKey: "secret", subscriptionConnectionID: UUID().uuidString))
            let file = try NativeRuntimeFileAssistance(contextID: UUID().uuidString.lowercased(), mode: .create)
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Hello", provider: provider, fileAssistance: file, subscriptionConnectionID: UUID().uuidString))
            XCTAssertThrowsError(try NativeModelEndpoint.canonicalBaseURL("http://127.0.0.1/v1", kind: kind))
            let forged = NativeLocalModelProvider(kind: kind, providerId: "other", modelId: "model", baseUrl: "")
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Hello", provider: forged, subscriptionConnectionID: UUID().uuidString))
        }
    }
}

@MainActor private final class SelectionMemoryPreferences: NativeModelPreferences {
    var value: Data?
    func read() throws -> Data? { value }
    func write(_ value: Data) throws { self.value = value }
}
private struct SelectionEmptyVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
