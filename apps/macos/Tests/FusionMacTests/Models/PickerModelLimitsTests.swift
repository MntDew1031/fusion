import Foundation
import XCTest
@testable import FusionMac

@MainActor final class PickerModelLimitsTests: XCTestCase {
    private let endpoint = "http://127.0.0.1:31031/v1"

    func test477EffectiveChatLimitsKeepConnectionModelAndChatPrecedence() async throws {
        struct Scenario {
            let name: String
            let connectionContext: Bool
            let chatContext: String?
            let modelContext: String
            let modelReply: String
            let chatAllowance: String?
            let context: Int
            let reply: Int
            let input: Int
        }
        let scenarios: [Scenario] = [
            .init(name: "none set", connectionContext: false, chatContext: "", modelContext: "", modelReply: "",
                  chatAllowance: nil, context: 16_384, reply: 8_192, input: 6_144),
            .init(name: "per-model reply only", connectionContext: false, chatContext: "", modelContext: "", modelReply: "4096",
                  chatAllowance: nil, context: 16_384, reply: 4_096, input: 6_144),
            .init(name: "connection only", connectionContext: true, chatContext: nil, modelContext: "", modelReply: "",
                  chatAllowance: nil, context: 131_072, reply: 32_768, input: 16_384),
            .init(name: "per-model only", connectionContext: false, chatContext: "", modelContext: "96000", modelReply: "4096",
                  chatAllowance: nil, context: 96_000, reply: 4_096, input: 16_384),
            .init(name: "connection and per-model", connectionContext: true, chatContext: nil, modelContext: "96000", modelReply: "4096",
                  chatAllowance: nil, context: 131_072, reply: 4_096, input: 16_384),
            .init(name: "chat override and per-model", connectionContext: true, chatContext: "65536", modelContext: "96000", modelReply: "4096",
                  chatAllowance: nil, context: 65_536, reply: 4_096, input: 16_384),
            .init(name: "chat generation allowance", connectionContext: true, chatContext: "65536", modelContext: "96000", modelReply: "4096",
                  chatAllowance: "2048", context: 65_536, reply: 2_048, input: 16_384),
        ]

        for scenario in scenarios {
            let f = try await PerChatSelectionFixture.make()
            if !scenario.connectionContext {
                try await f.local.save(kind: .litellm, baseURL: endpoint, modelID: "model-a",
                    customContextLimit: nil, apiKeyUpdate: .unchanged)
            }
            try f.selection.initializeLibrary(f.library)
            let chat = f.key(f.a)
            if let chatContext = scenario.chatContext {
                try f.selection.setContextLimit(chatContext, for: chat)
            }
            try f.selection.setModelLimitOverride(kind: .litellm, endpoint: endpoint,
                modelID: "model-a", contextLimitText: scenario.modelContext,
                requestedReplyLimitText: scenario.modelReply)
            if let allowance = scenario.chatAllowance {
                try f.selection.setOutputAllowance(allowance, for: chat)
            }

            let configuration = try f.selection.configuration(local: f.local, chat: chat)
            let resolved = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity,
                purpose: .conversation,
                providerMaximumOutputTokens: configuration.providerMaximumOutputTokens,
                localGenerationOutputAllowanceTokens: configuration.maximumTurnOutputTokens,
                requestedOutputOverrideTokens: configuration.requestedOutputOverrideTokens)
            XCTAssertEqual(resolved.capacity.limit, scenario.context, scenario.name)
            XCTAssertEqual(resolved.maximumOutputTokens, scenario.reply, scenario.name)
            XCTAssertEqual(resolved.budget.maximumEstimatedInputTokens, scenario.input, scenario.name)
            XCTAssertEqual(configuration.maximumTurnOutputTokens, scenario.chatAllowance.flatMap { Int($0) }, scenario.name)
        }
    }

    func testSettingsOverrideBindsExactRouteAndModelAndSurvivesReload() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.setContextLimit("", for: nil)
        try f.selection.setModelLimitOverride(kind: .litellm, endpoint: endpoint,
            modelID: "model-a", contextLimitText: "96000", requestedReplyLimitText: "4096")
        let configured = try f.selection.configuration(local: f.local)
        XCTAssertEqual(configured.contextCapacity?.limit, 96_000)
        XCTAssertEqual(configured.requestedOutputOverrideTokens, 4_096)
        XCTAssertNil(configured.maximumTurnOutputTokens)

        let reopened = NativeChatModelSelectionStore(defaults: f.defaults)
        reopened.load(local: f.local)
        XCTAssertEqual(reopened.modelLimitOverride(kind: .litellm, endpoint: endpoint,
            modelID: "model-a")?.contextLimit, 96_000)
        XCTAssertNil(reopened.modelLimitOverride(kind: .litellm, endpoint: endpoint,
            modelID: "model-b"))
        XCTAssertNil(reopened.modelLimitOverride(kind: .litellm,
            endpoint: "http://127.0.0.1:31032/v1", modelID: "model-a"))
    }

    func testProviderMetadataWinsAndChatManualContextWins() async throws {
        let f = try await PerChatSelectionFixture.make()
        try f.selection.setContextLimit("", for: nil)
        try f.selection.setModelLimitOverride(kind: .litellm, endpoint: endpoint,
            modelID: "model-a", contextLimitText: "96000", requestedReplyLimitText: "4096")
        try f.selection.updateCatalog([.init(id: "model-a", displayName: "A",
            contextAdvertisement: .advertised(128_000), providerMaximumOutputTokens: 2_048)],
            for: .litellm, routeID: f.local.catalogRouteID(for: .litellm))
        let metadata = try f.selection.configuration(local: f.local)
        XCTAssertEqual(metadata.providerMaximumOutputTokens, 2_048)
        XCTAssertNil(metadata.requestedOutputOverrideTokens)
        XCTAssertEqual(metadata.contextCapacity?.limit, NativeModelContextCapacity.fallbackLimit,
            "A synthetic catalog row alone is not a verified provider advertisement")
        let resolved = try NativeChatContextBudgetPolicy.resolve(metadata.contextCapacity,
            purpose: .conversation,
            providerMaximumOutputTokens: metadata.providerMaximumOutputTokens,
            localGenerationOutputAllowanceTokens: metadata.maximumTurnOutputTokens,
            requestedOutputOverrideTokens: metadata.requestedOutputOverrideTokens)
        XCTAssertEqual(resolved.maximumOutputTokens, 2_048)
        try f.selection.setContextLimit("65536", for: nil)
        XCTAssertEqual(try f.selection.configuration(local: f.local).contextCapacity?.limit, 65_536)
    }

    func testOverrideBoundsAndNoUnpersistedPublication() async throws {
        let f = try await PerChatSelectionFixture.make()
        let before = f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        for invalid in ["63", "32769", "-1", "4_096", "4096x"] {
            XCTAssertThrowsError(try f.selection.setModelLimitOverride(kind: .litellm,
                endpoint: endpoint, modelID: "model-a", contextLimitText: "96000",
                requestedReplyLimitText: invalid), invalid)
            XCTAssertEqual(f.defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), before)
        }
        try f.selection.setModelLimitOverride(kind: .litellm, endpoint: endpoint,
            modelID: "model-a", contextLimitText: "96000", requestedReplyLimitText: "32768")
        XCTAssertEqual(f.selection.modelLimitOverride(kind: .litellm, endpoint: endpoint,
            modelID: "model-a")?.requestedReplyLimitTokens, 32_768)
    }
}
