import XCTest
@testable import FusionMac

@MainActor
final class NativeModelSettingsSaveTests: XCTestCase {
    func testOneSaveStoresConnectionAndReplyLimitWhileKeepingModelContext() async throws {
        let fixture = try await PerChatSelectionFixture.make()
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .litellm, connections: fixture.local.connections)
        try fixture.selection.setModelLimitOverride(kind: draft.kind, endpoint: draft.baseURL,
            modelID: draft.modelID, contextLimitText: "96000", requestedReplyLimitText: "2048")

        draft.contextLimitText = "65536"
        let result = try await draft.save(replyLimitText: "4096", connections: fixture.local,
            selection: fixture.selection)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(fixture.local.connections.first { $0.kind == draft.kind }?.customContextLimit, 65_536)

        let reopened = NativeChatModelSelectionStore(defaults: fixture.defaults)
        reopened.load(local: fixture.local)
        let limits = try XCTUnwrap(draft.savedModelLimits(in: reopened))
        XCTAssertEqual(limits.contextLimit, 96_000)
        XCTAssertEqual(limits.requestedReplyLimitTokens, 4_096)
    }

    func testReplyLimitFailureLeavesConnectionSavedAndShowsExistingMessage() async throws {
        let fixture = try await PerChatSelectionFixture.make()
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .litellm, connections: fixture.local.connections)
        try fixture.selection.setModelLimitOverride(kind: draft.kind, endpoint: draft.baseURL,
            modelID: draft.modelID, contextLimitText: "96000", requestedReplyLimitText: "2048")

        draft.contextLimitText = "65536"
        let result = try await draft.save(replyLimitText: "32769", connections: fixture.local,
            selection: fixture.selection)
        XCTAssertEqual(result, .replyLimitNotSaved)
        XCTAssertEqual(result.message,
            "Connection saved, but the reply limit was not saved for this model. Check the value, then save again.")
        XCTAssertEqual(fixture.local.connections.first { $0.kind == draft.kind }?.customContextLimit, 65_536)
        let limits = try XCTUnwrap(draft.savedModelLimits(in: fixture.selection))
        XCTAssertEqual(limits.contextLimit, 96_000)
        XCTAssertEqual(limits.requestedReplyLimitTokens, 2_048)
    }

    func testClearRemovesOnlyTheSelectedModelsContextLimit() async throws {
        let fixture = try await PerChatSelectionFixture.make()
        var draft = NativeModelSettingsDraft()
        draft.load(kind: .litellm, connections: fixture.local.connections)
        for modelID in [draft.modelID, "model-b"] {
            try fixture.selection.setModelLimitOverride(kind: draft.kind, endpoint: draft.baseURL,
                modelID: modelID, contextLimitText: "96000", requestedReplyLimitText: "2048")
        }
        draft.modelID = "  model-a  "

        try draft.clearModelContextLimit(in: fixture.selection)
        let limits = try XCTUnwrap(draft.savedModelLimits(in: fixture.selection))
        XCTAssertNil(limits.contextLimit)
        XCTAssertEqual(limits.requestedReplyLimitTokens, 2_048)
        XCTAssertEqual(fixture.selection.modelLimitOverride(kind: draft.kind, endpoint: draft.baseURL,
            modelID: "model-b")?.contextLimit, 96_000)
    }
}
