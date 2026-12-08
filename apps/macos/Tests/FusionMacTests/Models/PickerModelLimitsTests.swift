import Foundation
import XCTest
@testable import FusionMac

@MainActor final class PickerModelLimitsTests: XCTestCase {
    private let endpoint = "http://127.0.0.1:31031/v1"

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
