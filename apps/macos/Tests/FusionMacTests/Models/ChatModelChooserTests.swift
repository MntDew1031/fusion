import XCTest
import FusionCore
@testable import FusionMac

@MainActor final class ChatModelChooserTests: XCTestCase {
    func testConnectionDisclosureOrdersNamedRecordsBeforeBothSubscriptions() {
        let names = ["LiteLLM", "llama.cpp", "Ollama", "Disabled"]
        let records = names.enumerated().map { index, name in
            NativeNamedModelConnection(id: UUID(), name: name,
                type: index == 2 ? .ollama : .openAICompatible,
                baseURL: "http://127.0.0.1:\(31031 + index)", isEnabled: index != 3)
        }
        let rows = ChatModelChooserPanel.connectionRows(records)
        XCTAssertEqual(rows.filter { row in
            if case .provider = row { return true }
            return false
        }, [.provider(.codex), .provider(.claude)], "The existing subscription rows are the control")
        XCTAssertEqual(rows, records.prefix(3).map(ChatModelChooserPanel.ConnectionRow.named) +
            [.provider(.codex), .provider(.claude)])
    }

    func testSameNameConnectionsKeepDistinctLabelsAndIndependentSearchResults() throws {
        let first = NativeNamedModelConnection(
            id: try XCTUnwrap(UUID(uuidString: "AABBCC11-0000-4000-8000-000000000001")),
            name: "Room", type: .openAICompatible, baseURL: "http://127.0.0.1:31210/v1",
            models: [.init(id: "birch", name: "Birch")])
        let other = NativeNamedModelConnection(
            id: try XCTUnwrap(UUID(uuidString: "AABBCC22-0000-4000-8000-000000000002")),
            name: "Room", type: .openAICompatible, baseURL: "http://127.0.0.1:31211/v1",
            models: [.init(id: "cedar", name: "Cedar"), .init(id: "hidden", name: "Hidden", isVisible: false)])
        let records = [first, other]
        XCTAssertEqual(NativeNamedModelPickerGroups.duplicateSuffix(first, among: records), "aabbcc1")
        XCTAssertEqual(NativeNamedModelPickerGroups.duplicateSuffix(other, among: records), "aabbcc2")
        XCTAssertEqual(records.filter { !NativeNamedModelPickerGroups.matchingModels($0, query: "cedar").isEmpty }
            .map(\.id), [other.id])
        XCTAssertEqual(records.flatMap { NativeNamedModelPickerGroups.matchingModels($0, query: "Room") }
            .map(\.id), ["birch", "cedar"])
    }

    func test77CProviderPickerLabelsKeepStoredIdentifiers() {
        XCTAssertEqual(NativeLocalProviderKind.localCases.map(\.connectionPickerName), [
            "Ollama", "llama.cpp", "LiteLLM", "OpenAI compatible", "OpenAI (frontier models)", "OpenRouter", "Anthropic"
        ])
        XCTAssertEqual(NativeLocalProviderKind.localCases.map(\.rawValue), [
            "ollama", "llamacpp", "litellm", "custom", "openai", "openrouter", "anthropic"
        ])
    }

    func testProviderPickerKeepsVLLMOnTheCompatibleRouteAndSeparatesAnthropicSetup() {
        XCTAssertEqual(NativeModelSettingsConnectionPreset.pickerCases.map(\.name), [
            "OpenAI (frontier models)", "OpenAI compatible", "OpenRouter", "vLLM", "Anthropic",
            "Ollama", "llama.cpp", "LiteLLM",
        ])
        let saved = NativeModelConnection(kind: .custom, baseURL: "http://127.0.0.1:4321/v1", modelID: "existing")
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .custom, connections: [saved])
        draft.apiKey = "synthetic-key"
        draft.changePreset(.vllm, connections: [saved])
        XCTAssertEqual(draft.kind, .custom)
        XCTAssertEqual(draft.baseURL, "http://localhost:8000/v1")
        XCTAssertTrue(draft.apiKey.isEmpty)
        draft.changePreset(.provider(.custom), connections: [saved])
        XCTAssertEqual(draft.baseURL, saved.baseURL)
        XCTAssertEqual(draft.modelID, saved.modelID)
        draft.changePreset(.provider(.anthropic), connections: [saved])
        XCTAssertEqual(draft.baseURL, "https://api.anthropic.com/v1")
        XCTAssertTrue(draft.apiKey.isEmpty)
    }

    func testSavedAnthropicKeyCanBeRemovedWithoutAnotherCatalogRequest() {
        let saved = NativeModelConnection(kind: .anthropic, baseURL: "https://api.anthropic.com/v1", modelID: "saved-model")
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .anthropic, connections: [saved])
        draft.removeSavedKey = true
        XCTAssertTrue(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved))
        draft.updateModelID("different-model")
        XCTAssertFalse(NativeModelSettingsSaveDecision.allowsSave(draft: draft, savedConnection: saved))
    }

    private let model = "example-legacy-qwen3.8:27b"
    private func presentation(catalog: [NativeChatModelOption]? = nil, loading: Bool = false,
                              error: String? = nil, manual: Int? = nil,
                              pending: Bool = false, keyFailed: Bool = false,
                              savedContext: Int? = nil) -> ChatModelChooserPresentation {
        .init(provider: .litellm, connection: .init(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: model,
              customContextLimit: manual), chosen: model, catalog: catalog, loading: loading, error: error,
              connected: true, credentialPending: pending, credentialFailed: keyFailed,
              lastReportedContextLimit: savedContext)
    }
    func testByteDistinctCatalogDoesNotConfirmSavedModelOrItsContext() {
        let nfc = "Caf\u{e9}", nfd = "Cafe\u{301}"
        let value = ChatModelChooserPresentation(provider: .litellm,
            connection: .init(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: nfc),
            chosen: nfc, catalog: [.init(id: nfd, displayName: "Model", contextAdvertisement: .advertised(131_072))],
            loading: false, error: nil, connected: true, credentialPending: false, credentialFailed: false)
        XCTAssertEqual(value.state, .unavailable)
        XCTAssertTrue(value.context.contains("Fusion fallback"))
        XCTAssertFalse(value.context.contains(131_072.formatted()))
        XCTAssertNotEqual(NativeChatModelOption(id: nfc, displayName: "Model"),
                          NativeChatModelOption(id: nfd, displayName: "Model"))
    }

    func testAdvertisementCannotSubstituteCanonicallyEqualModelWireBytes() async throws {
        let catalog = ChooserCatalogFixture()
        let (local, _, _, _) = try await fixture(catalog)
        let nfc = "Caf\u{e9}", nfd = "Cafe\u{301}", endpoint = "http://127.0.0.1:31031/v1"
        let discovery = Task { try await local.discoveredModels(kind: .litellm, baseURL: endpoint, apiKeyUpdate: .unchanged) }
        try await wait { await catalog.count == 1 }
        await catalog.finish(0, .success([.init(id: nfc, contextLimit: 131_072)]))
        _ = try await discovery.value
        let configuration = try local.chatConfiguration(choice: .init(provider: .litellm, endpoint: endpoint, modelID: nfd))
        XCTAssertEqual(Data(configuration.provider.modelId.utf8), Data(nfd.utf8))
        XCTAssertEqual(configuration.contextCapacity?.provenance, .fallback)
        try await local.save(kind: .litellm, baseURL: endpoint, modelID: nfd,
            advertisedContextLimit: 131_072, apiKeyUpdate: .unchanged)
        XCTAssertEqual(Data(try local.configuration(for: .litellm).provider.modelId.utf8), Data(nfd.utf8))
    }

    func testSavedChoiceIsNotConnectivityAndCatalogStatesRemainDistinct() {
        let rows = [NativeChatModelOption(id: model, displayName: model)]
        XCTAssertEqual(presentation().state, .configured)
        XCTAssertEqual(presentation(loading: true).state, .loading)
        XCTAssertEqual(presentation(catalog: rows, loading: true).state, .loading)
        XCTAssertTrue(presentation(catalog: rows, loading: true).detail.contains("last-known"))
        XCTAssertEqual(presentation(catalog: rows).state, .loaded)
        XCTAssertTrue(presentation(catalog: rows).detail.contains("not an inference"))
        XCTAssertEqual(presentation(catalog: []).state, .empty)
        XCTAssertEqual(presentation(error: "Offline").state, .failed)
        XCTAssertEqual(presentation(catalog: rows, error: "Offline").state, .stale)
        XCTAssertEqual(presentation(catalog: [.init(id: "different", displayName: "Different")]).state, .unavailable)
        XCTAssertEqual(presentation(pending: true).state, .waiting)
        XCTAssertEqual(presentation(keyFailed: true).state, .unavailable)
        for kind in [NativeLocalProviderKind.custom, .codex, .claude] {
            let value = ChatModelChooserPresentation(provider: kind, connection: nil, chosen: "", catalog: nil,
                loading: false, error: nil, connected: false, credentialPending: false, credentialFailed: false)
            XCTAssertEqual(value.state, .unavailable)
        }
    }
    func testContextReportsOriginWithoutChangingPlanningOrConfusingOutput() {
        let rows = [NativeChatModelOption(id: model, displayName: model, contextAdvertisement: .advertised(131_072))]
        let manual = presentation(catalog: rows, manual: 65_536)
        XCTAssertTrue(manual.context.contains("Manual"))
        XCTAssertTrue(manual.context.contains(65_536.formatted()))
        XCTAssertFalse(manual.context.contains(131_072.formatted()))
        XCTAssertTrue(manual.planning.contains("Fusion input budget:"))
        XCTAssertTrue(manual.planning.contains("estimated tokens"))
        XCTAssertTrue(manual.planning.contains("Server token counts use different accounting"))
        XCTAssertTrue(manual.planning.contains(16_384.formatted()))
        XCTAssertFalse(manual.planning.contains(" of \(65_536.formatted()) tokens"))
        let reported = presentation(catalog: rows)
        XCTAssertTrue(reported.context.contains("Fusion fallback"))
        XCTAssertTrue(reported.context.contains("catalog reports \(131_072.formatted())"))
        XCTAssertTrue(reported.planning.contains("Fusion input budget:"))
        XCTAssertTrue(reported.planning.contains("estimated tokens"))
        XCTAssertTrue(reported.planning.contains("Server token counts use different accounting"))
        XCTAssertFalse(reported.planning.contains(" of \(131_072.formatted()) tokens"))
        XCTAssertTrue(reported.planning.contains(6_144.formatted()))
        XCTAssertTrue(reported.output.contains(8_192.formatted()))
        XCTAssertTrue(reported.output.contains("tokens requested"))
        XCTAssertTrue(reported.output.contains("Fusion default"))
        XCTAssertTrue(reported.planning.contains("output and framing have separate reserves"))
        XCTAssertTrue(presentation(catalog: rows, error: "Offline").context.contains("last-known"))
        XCTAssertTrue(presentation().context.contains("Fusion fallback"))
        let ambiguous = [NativeChatModelOption(id: model, displayName: model, contextAdvertisement: .ambiguous)]
        XCTAssertTrue(presentation(catalog: ambiguous).context.contains("Fusion fallback"))
        let invalid = presentation(catalog: [.init(id: model, displayName: model, contextAdvertisement: .advertised(-1))])
        XCTAssertTrue(invalid.context.contains("Fusion fallback"))
        XCTAssertFalse(invalid.context.contains("catalog reports"))
        let saved = presentation(savedContext: 131_072)
        XCTAssertTrue(saved.context.contains("Previously reported \(131_072.formatted()) (saved, not reverified)"))
        XCTAssertFalse(saved.context.contains("catalog reports"))
    }
    func testClaudeCatalogDescribesSessionEvidenceWithoutClaimingEntitlementOrAvailability() {
        let model = NativeChatModelOption(id: "claude-opus-4-7[1m]", displayName: "Claude Opus")
        let loaded = ChatModelChooserPresentation(provider: .claude, connection: nil,
            chosen: model.id, catalog: [model], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        XCTAssertEqual(loaded.state, .loaded)
        XCTAssertEqual(loaded.status, "Catalog loaded · 1 model")
        XCTAssertTrue(loaded.detail.contains("reported by the connected Claude Code session"))
        XCTAssertTrue(loaded.detail.contains("not proof"))
        XCTAssertTrue(loaded.context.contains("Unknown"))
        let warned = ChatModelChooserPresentation(provider: .claude, connection: nil,
            chosen: model.id, catalog: [model], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false,
            warning: "Some reported models are unavailable in Fusion.")
        XCTAssertEqual(warned.state, .loaded)
        XCTAssertEqual(warned.status, "Catalog loaded · 1 model")
        XCTAssertTrue(warned.needsAttention)
        XCTAssertTrue(warned.detail.contains("Some reported models are unavailable in Fusion."))
        let allFiltered = ChatModelChooserPresentation(provider: .claude, connection: nil,
            chosen: model.id, catalog: [], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false,
            warning: "Some reported models are unavailable in Fusion.")
        XCTAssertEqual(allFiltered.state, .empty)
        XCTAssertEqual(allFiltered.status, "No supported models")
        XCTAssertTrue(allFiltered.detail.contains("Some reported models are unavailable in Fusion."))
        XCTAssertFalse(allFiltered.detail.contains("returned no models"))
        let missingChoice = ChatModelChooserPresentation(provider: .claude, connection: nil,
            chosen: "saved-unlisted", catalog: [model], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false,
            warning: "Some reported models are unavailable in Fusion.")
        XCTAssertEqual(missingChoice.state, .unavailable)
        XCTAssertTrue(missingChoice.detail.contains("Some reported models are unavailable in Fusion."))
        let stale = ChatModelChooserPresentation(provider: .claude, connection: nil,
            chosen: model.id, catalog: [model], loading: false, error: "Offline",
            connected: true, credentialPending: false, credentialFailed: false)
        XCTAssertEqual(stale.state, .stale)
        XCTAssertEqual(stale.detail, "Offline")
    }
    func testClaudeResolvedMetadataIsDisplayedAndSearchableWithoutCollapsingAliases() {
        let rows: [NativeChatModelOption] = [
            .init(id: "default", displayName: "Default", reportedResolvedModelID: "claude-opus-5-5"),
            .init(id: "opus", displayName: "Opus", reportedResolvedModelID: "claude-opus-5-5")
        ]
        XCTAssertEqual(rows[0].reportedResolvedLabel, "Catalog reports: claude-opus-5-5")
        XCTAssertEqual(rows[1].reportedResolvedLabel, "Catalog reports: claude-opus-5-5")
        XCTAssertEqual(ChatModelChooserPresentation.filtered(rows, query: "OPUS-5-5").map(\.id), ["default", "opus"])
        XCTAssertEqual(ChatModelChooserPresentation.filtered(rows, query: "default").map(\.id), ["default"])
        XCTAssertEqual(rows.map(\.wireID), [Data("default".utf8), Data("opus".utf8)])
        XCTAssertNil(NativeChatModelOption(id: "saved-unlisted", displayName: "saved-unlisted").reportedResolvedLabel)
        XCTAssertNil(NativeChatModelOption(id: "codex-a", displayName: "Codex A").reportedResolvedLabel)
    }
    func testCodexCatalogDescriptionAndReasoningIntentStayBoundToAccountAndChoice() async throws {
        let (local, selection, _, _) = try await fixture(ChooserCatalogFixture())
        let option = NativeChatModelOption(id: "codex-a", displayName: "Codex A",
            reasoningEfforts: [.init(effort: "high", description: "Thorough")])
        try selection.updateCatalog([option], for: .codex)
        try selection.selectProvider(.codex)
        try selection.selectModel("codex-a", local: local)
        let presentation = ChatModelChooserPresentation(provider: .codex, connection: nil,
            chosen: "codex-a", catalog: [option], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        XCTAssertTrue(presentation.detail.contains("connected Codex client"))
        XCTAssertTrue(presentation.detail.contains("not proof"))
        let revision = try XCTUnwrap(selection.choices(for: nil)?.revision)
        let intent = ChatModelReasoningIntent(chatKey: nil, revision: revision,
            modelID: "codex-a", subscriptionConnectionID: "account-A")
        XCTAssertTrue(intent.isCurrent(chatKey: nil, selection: selection,
            subscriptionConnectionID: "account-A", catalog: [option]))
        XCTAssertFalse(intent.isCurrent(chatKey: nil, selection: selection,
            subscriptionConnectionID: "account-B", catalog: [option]))
        XCTAssertFalse(intent.isCurrent(chatKey: nil, selection: selection,
            subscriptionConnectionID: "account-A", catalog: []))
        try selection.setReasoningEffort("high", for: nil)
        XCTAssertFalse(intent.isCurrent(chatKey: nil, selection: selection,
            subscriptionConnectionID: "account-A", catalog: [option]))
        let refreshed = ChatModelReasoningIntent(chatKey: nil,
            revision: try XCTUnwrap(selection.choices(for: nil)?.revision),
            modelID: "codex-a", subscriptionConnectionID: "account-A")
        XCTAssertTrue(refreshed.isCurrent(chatKey: nil, selection: selection,
            subscriptionConnectionID: "account-A", catalog: [option]))
        try selection.setReasoningEffort(nil, for: nil)
        XCTAssertNil(selection.reasoningEffort())
        XCTAssertFalse(refreshed.isCurrent(chatKey: nil, selection: selection,
            subscriptionConnectionID: "account-A", catalog: [option]),
            "An external edit must still invalidate a previously captured intent")
    }
    func testChatGPTChoiceIntentRequiresExactSavedReferenceGenerationAndLiveTicketEvenForSameSlug() async throws {
        let (local, selection, _, _) = try await fixture(ChooserCatalogFixture())
        let registration = UUID(), generation = UUID()
        var currentGeneration = generation
        selection.bindChatGPTConnections(registered: { $0 == registration },
            generation: { $0 == registration ? currentGeneration : nil })
        let model = NativeChatModelOption(id: "same-model", displayName: "ChatGPT model")
        try selection.updateCatalog([.init(id: model.id, displayName: "Managed model")], for: .codex)
        try selection.selectCodexConnection(.chatGPTRegistration(registration))
        try selection.updateCatalog([model], for: .codex, routeID: generation,
            codexConnection: .chatGPTRegistration(registration))
        try selection.selectModel(model.id, local: local)
        let intent = ChatModelChoiceIntent(provider: .codex, modelID: model.id,
            connection: nil, routeID: nil, subscriptionConnectionID: "ticket-A",
            codexConnection: .chatGPTRegistration(registration), catalogGeneration: generation)
        XCTAssertTrue(intent.isCurrent(selection: selection, local: local,
            subscriptionConnectionID: "ticket-A", catalogGeneration: generation, catalog: [model]))
        let missingTicket = ChatModelChoiceIntent(provider: .codex, modelID: model.id,
            connection: nil, routeID: nil, codexConnection: .chatGPTRegistration(registration),
            catalogGeneration: generation)
        XCTAssertFalse(missingTicket.isCurrent(selection: selection, local: local,
            subscriptionConnectionID: nil, catalogGeneration: generation, catalog: [model]))
        XCTAssertFalse(intent.isCurrent(selection: selection, local: local,
            subscriptionConnectionID: "ticket-B", catalogGeneration: generation, catalog: [model]))
        currentGeneration = UUID()
        XCTAssertFalse(intent.isCurrent(selection: selection, local: local,
            subscriptionConnectionID: "ticket-A", catalogGeneration: currentGeneration, catalog: [model]))
        currentGeneration = generation
        try selection.selectCodexConnection(.managedCodex)
        try selection.selectModel(model.id, local: local)
        XCTAssertFalse(intent.isCurrent(selection: selection, local: local,
            subscriptionConnectionID: "ticket-A", catalogGeneration: generation, catalog: [model]))
    }
    func testMergedChatGPTPromotionPersistsExactReferenceAndPreservesSavedModelAndReasoning() async throws {
        let (local, selection, _, defaults) = try await fixture(ChooserCatalogFixture())
        let original = UUID(), replacement = UUID(), generation = UUID()
        var active: UUID? = original
        let option = NativeChatModelOption(id: "saved-codex-model", displayName: "Saved model",
            reasoningEfforts: [.init(effort: "high", description: "High")])
        try selection.selectProvider(.codex)
        try selection.updateCatalog([option], for: .codex)
        try selection.selectModel(option.id, local: local)
        try selection.setReasoningEffort("high", for: nil)
        XCTAssertEqual(selection.codexConnection(for: nil), .managedCodex)
        selection.bindChatGPTConnections(registered: { $0 == active }, generation: { $0 == active ? generation : nil },
            mergedRegistration: { active == original ? active : nil })
        try selection.promoteManagedCodexChoices(to: original)
        XCTAssertEqual(selection.codexConnection(for: nil), .chatGPTRegistration(original))
        XCTAssertEqual(selection.choice(for: nil)?.modelID, option.id)
        XCTAssertEqual(selection.reasoningEffort(), "high")

        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        restored.bindChatGPTConnections(registered: { $0 == active }, generation: { $0 == active ? generation : nil },
            mergedRegistration: { active == original ? active : nil })
        XCTAssertEqual(restored.effectiveCodexConnection(for: nil), .chatGPTRegistration(original))
        active = nil
        XCTAssertFalse(restored.routeAvailable(for: nil, local: local))
        active = replacement
        XCTAssertEqual(restored.effectiveCodexConnection(for: nil), .chatGPTRegistration(original))
        XCTAssertFalse(restored.routeAvailable(for: nil, local: local))
        XCTAssertEqual(restored.choice(for: nil)?.modelID, option.id)
        XCTAssertEqual(restored.reasoningEffort(), "high")
    }
    func testMergedChatGPTRouteRefusesUnpromotedManagedAndStaleSavedRegistrations() async throws {
        let (local, selection, _, _) = try await fixture(ChooserCatalogFixture())
        let original = UUID(), different = UUID(), generation = UUID()
        var active: UUID? = nil
        selection.bindChatGPTConnections(registered: { $0 == active }, generation: { $0 == active ? generation : nil },
            mergedRegistration: { active == original ? active : nil })
        try selection.selectProvider(.codex)
        XCTAssertEqual(selection.codexConnection(for: nil), .managedCodex)
        XCTAssertNil(selection.effectiveCodexConnection(for: nil))
        XCTAssertFalse(selection.routeAvailable(for: nil, local: local))
        active = original
        XCTAssertThrowsError(try selection.promoteManagedCodexChoices(to: different))
        XCTAssertEqual(selection.codexConnection(for: nil), .managedCodex)
        active = different
        XCTAssertThrowsError(try selection.promoteManagedCodexChoices(to: different),
                             "A delayed legacy choice must not move to a later registration")
        XCTAssertEqual(selection.codexConnection(for: nil), .managedCodex)
        active = original
        try selection.promoteManagedCodexChoices(to: original)
        active = different
        XCTAssertEqual(selection.effectiveCodexConnection(for: nil), .chatGPTRegistration(original))
        XCTAssertFalse(selection.routeAvailable(for: nil, local: local))
    }
    func testUnresolvedChatGPTChoiceRemainsVisibleWithProviderDefaultReasoning() async throws {
        let (local, selection, _, _) = try await fixture(ChooserCatalogFixture())
        let registration = UUID()
        selection.bindChatGPTConnections(registered: { $0 == registration }, generation: { _ in nil })
        try selection.selectCodexConnection(.chatGPTRegistration(registration))
        XCTAssertFalse(selection.routeAvailable(for: nil, local: local))
        let presentation = ChatModelChooserPresentation(provider: .codex, connection: nil,
            chosen: "saved-model", catalog: nil, loading: false, error: nil,
            connected: false, credentialPending: false, credentialFailed: false,
            selectionProblem: "Saved ChatGPT connection unavailable",
            codexConnection: .chatGPTRegistration(registration))
        XCTAssertEqual(presentation.state, .unavailable)
        XCTAssertEqual(presentation.destination, "ChatGPT in Fusion")
        XCTAssertEqual(presentation.status, "Saved choice unavailable")
        XCTAssertTrue(presentation.output.contains("Provider-managed"))
        let revision = try XCTUnwrap(selection.choices(for: nil)?.revision)
        let reasoning = ChatModelReasoningIntent(chatKey: nil, revision: revision, modelID: "saved-model",
            subscriptionConnectionID: "ticket", codexConnection: .chatGPTRegistration(registration))
        XCTAssertFalse(reasoning.isCurrent(chatKey: nil, selection: selection,
            subscriptionConnectionID: "ticket", catalog: [.init(id: "saved-model", displayName: "Saved")]))
    }
    func testUnavailableReasoningDoesNotAskToReplaceAWorkingConnection() {
        let model = NativeChatModelOption(id: "codex-fixture", displayName: "Synthetic model")
        let reason = "Saved reasoning level is not listed for this model."
        let value = ChatModelChooserPresentation(provider: .codex, connection: nil,
            chosen: model.id, catalog: [model], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false, selectionProblem: reason)
        XCTAssertEqual(value.state, .unavailable)
        XCTAssertEqual(value.status, "Saved choice unavailable")
        XCTAssertEqual(value.detail, reason)
        let plural = presentation(catalog: [.init(id: self.model, displayName: self.model), model])
        XCTAssertEqual(plural.status, "Catalog loaded · 2 models")
    }
    func testDestinationNeverRendersCredentialURLsOrArbitraryPaths() {
        for url in ["http://user:secret@127.0.0.1/v1", "http://127.0.0.1/v1?key=secret", "http://127.0.0.1/v1#secret", "http://127.0.0.1/secret/v1"] {
            let value = ChatModelChooserPresentation.destination(provider: .litellm,
                connection: .init(kind: .litellm, baseURL: url, modelID: model))
            XCTAssertFalse(value.contains("secret")); XCTAssertFalse(value.contains("user"))
        }
        XCTAssertEqual(presentation().destination, "http://127.0.0.1:31031")
        XCTAssertEqual(ChatModelChooserPresentation.destination(provider: .litellm,
            connection: .init(kind: .litellm, baseURL: "http://[::1]:4000/v1", modelID: model)), "http://[::1]:4000")
    }
    func testLongCatalogSearchUsesNamesAndExactIDsAndPreservesOrder() {
        let rows = (0..<1000).map { NativeChatModelOption(id: "model-\($0)", displayName: "Coding model \($0)") }
        XCTAssertEqual(ChatModelChooserPresentation.filtered(rows, query: " CODING   999 ").map(\.id), ["model-999"])
        XCTAssertEqual(ChatModelChooserPresentation.filtered(rows, query: "model-314").map(\.id), ["model-314"])
        XCTAssertTrue(ChatModelChooserPresentation.filtered(rows, query: "no match").isEmpty)
        XCTAssertEqual(ChatModelChooserPresentation.filtered(rows, query: "  "), rows)
    }

    func testLongCatalogFilterTimingBaseline() throws {
        let rows = (0..<1_000).map { NativeChatModelOption(id: "model-\($0)", displayName: "Coding model \($0)") }
        let queries = ["", "coding", "model-314", "no match"]
        var samples: [Double] = []
        for _ in 0..<7 {
            let start = ProcessInfo.processInfo.systemUptime
            var checksum = 0
            for _ in 0..<25 {
                for query in queries { checksum += ChatModelChooserPresentation.filtered(rows, query: query).count }
            }
            samples.append((ProcessInfo.processInfo.systemUptime - start) * 1_000)
            XCTAssertEqual(checksum, 50_025)
        }
        // Descriptive only: filtering work is not native typing latency or a release threshold.
        let bytes = try JSONSerialization.data(withJSONObject: ["models": 1_000, "queriesPerSample": 100, "milliseconds": samples], options: .sortedKeys)
        print("CHOOSER-FILTER-BASELINE " + String(decoding: bytes, as: UTF8.self))
    }

    func testRefreshFailureKeepsOnlySameRouteLastKnownCatalogAndManualSetting() async throws {
        let catalog = ChooserCatalogFixture()
        let (local, selection, _, _) = try await fixture(catalog)
        let first = Task { await selection.refreshLocalCatalog(for: .litellm, local: local) }
        try await wait { await catalog.count == 1 }
        await catalog.finish(0, .success([.init(id: model, contextLimit: 131_072), .init(id: "other", contextLimit: nil)]))
        await first.value
        XCTAssertEqual(selection.currentCatalog(for: .litellm, local: local)?.count, 2)
        let second = Task { await selection.refreshLocalCatalog(for: .litellm, local: local) }
        try await wait { await catalog.count == 2 }
        await catalog.finish(1, .failure(NativeModelConnectionError.unreachable))
        await second.value
        XCTAssertEqual(selection.currentCatalog(for: .litellm, local: local)?.count, 2)
        XCTAssertNotNil(selection.currentCatalogError(for: .litellm, local: local))
        XCTAssertEqual(local.connections.first { $0.kind == .litellm }?.customContextLimit, 131_072)
        XCTAssertEqual(try local.chatConfiguration(for: .litellm).contextCapacity?.provenance, .manual)
        try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:41031/v1", modelID: "saved-only", apiKeyUpdate: .unchanged)
        XCTAssertNil(selection.currentCatalog(for: .litellm, local: local))
        XCTAssertNil(selection.currentCatalogError(for: .litellm, local: local))
        XCTAssertEqual(selection.options(for: .litellm, local: local).map(\.id), [model])
        XCTAssertThrowsError(try selection.configuration(local: local), "Endpoint edits require explicit rebind")
        XCTAssertThrowsError(try selection.selectModel("other", local: local))
    }
    func testLateSuccessAndFailureCannotRebindCatalogOrEndNewLoading() async throws {
        for lateFailure in [false, true] {
            let catalog = ChooserCatalogFixture()
            let (local, selection, _, _) = try await fixture(catalog)
            let old = Task { await selection.refreshLocalCatalog(for: .litellm, local: local) }
            try await wait { await catalog.count == 1 }
            // Same URL, new credential revision: endpoint equality alone is insufficient.
            try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: model, apiKeyUpdate: .replace("synthetic-only"))
            let latest = Task { await selection.refreshLocalCatalog(for: .litellm, local: local) }
            try await wait { await catalog.count == 2 }
            await catalog.finish(0, lateFailure ? .failure(NativeModelConnectionError.authentication) : .success([.init(id: "old", contextLimit: nil)]))
            await old.value
            XCTAssertTrue(selection.loadingProviders.contains(.litellm))
            XCTAssertNil(selection.currentCatalog(for: .litellm, local: local))
            XCTAssertNil(selection.currentCatalogError(for: .litellm, local: local))
            await catalog.finish(1, .success([.init(id: model, contextLimit: nil)]))
            await latest.value
            XCTAssertFalse(selection.loadingProviders.contains(.litellm))
            XCTAssertEqual(selection.currentCatalog(for: .litellm, local: local)?.map(\.id), [model])
        }
    }
    func testRestartRestoresChoicesNotCatalogEvidenceAndDoesNotDispatch() async throws {
        let catalog = ChooserCatalogFixture()
        let (local, selection, preferences, defaults) = try await fixture(catalog)
        try selection.updateCatalog([.init(id: model, displayName: model)], for: .litellm, routeID: local.catalogRouteID(for: .litellm))
        try selection.selectProvider(.ollama)
        try selection.selectProvider(.litellm)
        let revision = try local.runConfigurationSnapshot(for: .litellm).revision
        try selection.selectModel(model, local: local)
        XCTAssertEqual(try local.runConfigurationSnapshot(for: .litellm).revision, revision, "Reselecting the same model must preserve live context proof and configuration")
        XCTAssertEqual(local.connections.first { $0.kind == .litellm }?.customContextLimit, 131_072)
        let relaunched = NativeModelConnectionStore(preferences: preferences, vault: ChooserVaultFixture(), catalog: catalog)
        await relaunched.load()
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: relaunched)
        XCTAssertEqual(restored.selectedProvider, .litellm)
        XCTAssertEqual(restored.modelID(for: .litellm, local: relaunched), model)
        XCTAssertNil(restored.currentCatalog(for: .litellm, local: relaunched))
        XCTAssertEqual(relaunched.connections.first { $0.kind == .litellm }?.customContextLimit, 131_072)
        let calls = await catalog.count
        XCTAssertEqual(calls, 0)
    }
    func testCorruptPreferencesAreUnavailableNotConfigured() async throws {
        let preferences = ChooserPreferencesFixture()
        preferences.data = Data("invalid".utf8)
        let local = NativeModelConnectionStore(preferences: preferences, vault: ChooserVaultFixture(), catalog: ChooserCatalogFixture())
        await local.load()
        XCTAssertTrue(local.hasUnavailablePreferences)
        let value = ChatModelChooserPresentation(provider: .ollama, connection: local.connections.first, chosen: "saved",
            catalog: nil, loading: false, error: nil, connected: true, credentialPending: false, credentialFailed: false,
            preferencesUnavailable: local.hasUnavailablePreferences)
        XCTAssertEqual(value.state, .unavailable)
        XCTAssertEqual(value.destination, "Connection settings unavailable")
        XCTAssertEqual(value.status, "Connection settings unavailable")
        XCTAssertThrowsError(try local.configuration())
    }
    func testManualResetConfirmationRejectsReboundConnectionAndCatalogRemoval() async throws {
        let (local, selection, _, _) = try await fixture(ChooserCatalogFixture())
        let route = try XCTUnwrap(local.catalogRouteID(for: .litellm))
        try selection.updateCatalog([.init(id: "other", displayName: "Other")], for: .litellm, routeID: route)
        let intent = ChatModelChoiceIntent(provider: .litellm, modelID: "other", connection: local.connections.first { $0.kind == .litellm }, routeID: route)
        XCTAssertTrue(intent.isCurrent(selection: selection, local: local))
        try selection.selectProvider(.ollama)
        XCTAssertFalse(intent.isCurrent(selection: selection, local: local))
        try selection.selectProvider(.litellm)
        try selection.updateCatalog([], for: .litellm, routeID: route)
        XCTAssertFalse(intent.isCurrent(selection: selection, local: local))
        try selection.updateCatalog([.init(id: "other", displayName: "Other")], for: .litellm, routeID: route)
        try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: model, customContextLimit: 65_536, apiKeyUpdate: .unchanged)
        XCTAssertFalse(intent.isCurrent(selection: selection, local: local))
        XCTAssertEqual(local.connections.first { $0.kind == .litellm }?.customContextLimit, 65_536)
    }

    func testNextMessageChoiceDoesNotRetargetRunningChatOrMutateSiblingDraft() async throws {
        let f = try await PerChatSelectionFixture.make()
        let local = f.local, selection = f.selection, defaults = f.defaults
        try selection.initializeLibrary(f.library)
        let a = f.key(f.a), b = f.key(f.b)
        try selection.selectProvider(.ollama, for: b)
        let firstRuntime = ChooserTurnFixture(), secondRuntime = ChooserTurnFixture()
        let first = NativeChatPaneStore(paneID: UUID(), runtime: firstRuntime, provider: .developerDefault,
            configuration: { try selection.configuration(local: local, chat: a) })
        let sibling = NativeChatPaneStore(paneID: UUID(), runtime: secondRuntime, provider: .developerDefault,
            configuration: { try selection.configuration(local: local, chat: b) })
        first.draft = "First synthetic chat"
        sibling.draft = "Unsent sibling draft"
        XCTAssertTrue(first.send())
        try await wait { await firstRuntime.requests.count == 1 }
        try selection.selectProvider(.ollama, for: a)
        try selection.selectProvider(.custom, for: a)
        XCTAssertEqual(first.activeProvider?.kind, .litellm)
        XCTAssertEqual(sibling.draft, "Unsent sibling draft")
        XCTAssertTrue(sibling.messages.isEmpty)
        let firstRequests = await firstRuntime.requests
        XCTAssertEqual(firstRequests.first?.provider.modelId, "model-a")
        XCTAssertEqual(firstRequests.first?.provider.baseUrl, "http://127.0.0.1:31031/v1")
        XCTAssertNil(firstRequests.first?.workspace)
        await firstRuntime.complete()
        try await wait { first.state == .idle }
        let firstMessages = first.messages
        XCTAssertTrue(sibling.send())
        try await wait { await secondRuntime.requests.count == 1 }
        let secondRequests = await secondRuntime.requests
        XCTAssertEqual(secondRequests.first?.provider.kind, .ollama)
        XCTAssertNil(secondRequests.first?.workspace)
        await secondRuntime.complete()
        try await wait { sibling.state == .idle }
        XCTAssertEqual(first.messages, firstMessages)
        let restored = NativeChatModelSelectionStore(defaults: defaults)
        restored.load(local: local)
        XCTAssertEqual(restored.provider(for: a), .custom)
        XCTAssertEqual(restored.provider(for: b), .ollama)
        XCTAssertEqual(try restored.configuration(local: local, chat: b).provider, secondRequests.first?.provider)
    }

    func testWorkspaceResolvesOwningPaneNotFocusedSiblingAndSeedsNewChat() async throws {
        let f = try await PerChatSelectionFixture.make()
        let runtime = ChooserTurnFixture()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        workspace.bindChatModels(f.selection, local: f.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(f.library)
        try f.selection.initializeLibrary(f.library)
        try f.selection.selectProvider(.ollama, for: f.key(f.b))
        try f.selection.setOutputAllowance("2048", for: f.key(f.a))
        try f.selection.setOutputAllowance("4096", for: f.key(f.b))
        let firstID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let first = try XCTUnwrap(workspace.chatStore(for: firstID)); first.select(threadID: f.a)
        workspace.add(.chat)
        let secondID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat && $0.id != firstID }?.id)
        let second = try XCTUnwrap(workspace.chatStore(for: secondID)); second.select(threadID: f.b)
        workspace.focus(secondID)
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: firstID).provider.kind, .litellm)
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: secondID).provider.kind, .ollama)
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: firstID).maximumTurnOutputTokens, 2_048)
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: secondID).maximumTurnOutputTokens, 4_096)
        first.draft = "Synthetic owning-pane request"; XCTAssertTrue(first.send())
        try await wait { await runtime.requests.count == 1 }
        let captured = await runtime.requests
        XCTAssertEqual(captured.first?.provider.modelId, "model-a")
        XCTAssertNil(captured.first?.maximumTurnOutputTokens)
        XCTAssertEqual(captured.first?.contextPolicy?.outputReserveTokens, 2_048,
                       "The owning pane keeps its reply reserve for context planning.")
        await runtime.complete(); try await wait { !first.isRunning }
        try f.selection.selectProvider(.ollama)
        workspace.createChat(in: secondID)
        try await wait { f.library.threads.count == 3 }
        let created = try XCTUnwrap(second.selectedThreadID)
        XCTAssertEqual(try f.configuration(f.key(created)).provider.kind, .ollama)
        XCTAssertEqual(try f.configuration(f.key(f.a)).provider.kind, .litellm)
        _ = await workspace.finishNativeClose()?.value
    }

    func testEndpointEditThenStopSettlesCapturedRunWithoutRedispatch() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.initializeLibrary(f.library)
        let key = f.key(f.a), runtime = ChooserTurnFixture()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault,
            configuration: { try f.configuration(key) }, library: f.library, initialSelection: .restored(f.a))
        pane.draft = "Synthetic cancellation"; XCTAssertTrue(pane.send())
        try await wait { await runtime.requests.count == 1 }
        let started = await runtime.requests
        let request = try XCTUnwrap(started.first)
        try await f.local.save(kind: .litellm, baseURL: "http://127.0.0.1:41031/v1", modelID: "replacement", apiKeyUpdate: .unchanged)
        XCTAssertEqual(pane.activeProvider?.baseUrl, request.provider.baseUrl)
        pane.cancel(); await pane.drain().value
        try await wait { !pane.isRunning }
        let requests = await runtime.requests
        XCTAssertEqual(requests.count, 1)
        let thread = try XCTUnwrap(f.library.thread(id: f.a))
        XCTAssertEqual(thread.executions.map(\.status), [.cancelled])
        XCTAssertEqual(thread.executions.first?.executionID, request.requestID)
        XCTAssertThrowsError(try f.configuration(key))
        await pane.retire().value
    }

    private func fixture(_ catalog: ChooserCatalogFixture) async throws -> (NativeModelConnectionStore, NativeChatModelSelectionStore, ChooserPreferencesFixture, UserDefaults) {
        let suite = "FusionChooser-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let preferences = ChooserPreferencesFixture()
        let local = NativeModelConnectionStore(preferences: preferences, vault: ChooserVaultFixture(), catalog: catalog)
        await local.load()
        try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1", modelID: model,
            customContextLimit: 131_072, apiKeyUpdate: .unchanged)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        selection.load(local: local)
        return (local, selection, preferences, defaults)
    }
    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Synthetic request did not reach the expected boundary")
        throw NativeModelConnectionError.timedOut
    }
}

@MainActor private final class ChooserPreferencesFixture: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}
private struct ChooserVaultFixture: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
}
private actor ChooserCatalogFixture: NativeModelCatalog {
    private var pending: [CheckedContinuation<[NativeDiscoveredModel], Error>?] = []
    var count: Int { pending.count }
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel] {
        try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func finish(_ index: Int, _ result: Result<[NativeDiscoveredModel], Error>) {
        pending[index]?.resume(with: result); pending[index] = nil
    }
}

private actor ChooserTurnFixture: LegacyPreparedTestRuntime {
    var requests: [NativeRuntimeGenerateRequest] = []
    private var stream: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await self.start(request, continuation) } }
    }
    private func start(_ request: NativeRuntimeGenerateRequest, _ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request); stream = continuation
    }
    func complete() {
        stream?.yield(.completed(text: "Synthetic answer", finishReason: "stop", usage: nil)); stream?.finish(); stream = nil
    }
    func cancel(requestID: String) { stream?.finish(throwing: CancellationError()); stream = nil }
}
