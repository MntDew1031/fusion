import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class Native74RApprovalPersistenceTests: XCTestCase {
    func testFullAccessDefaultCannotElevateUnboundOrNewChatAccess() {
        let settings = NativeAgentApprovalSettings()
        settings.setMode(.fullAccess)
        let preferences = NativeChatApprovalPreferences()
        let access = WorkspaceChatAccess(approvalSettings: settings, approvalPreferences: preferences)
        let key = NativeChatModelSelectionKey(ownerID: LocalProfileID(), threadID: UUID())
        XCTAssertEqual(access.projectReads.approvalMode, .approveForMe)
        let chat = access.session(for: key)
        XCTAssertEqual(chat.approvalMode, .approveForMe)
        XCTAssertFalse(chat.allowsEditing)
        XCTAssertFalse(chat.allowsCommands)
        preferences.confirmFullAccess(for: key)
        XCTAssertEqual(chat.approvalMode, .fullAccess)
        XCTAssertEqual(access.projectReads.approvalMode, .approveForMe)
        let sibling = access.session(for: .init(ownerID: key.ownerID, threadID: UUID()))
        XCTAssertEqual(sibling.approvalMode, .approveForMe)
        XCTAssertFalse(preferences.hasConfirmedFullAccess(for: .init(ownerID: key.ownerID, threadID: UUID())))
    }

    func testConfirmedChatRetainsModeAcrossModelChangeAndFreshWorkspaceWithoutConfirmingNewChats() async throws {
        let fixture = try await PerChatSelectionFixture.make()
        defer { fixture.remove() }
        let suite = "FusionMacTests.Approval74R." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = NativeAgentApprovalSettings(defaults: defaults)
        settings.setMode(.fullAccess)
        let preferences = NativeChatApprovalPreferences(defaults: defaults)
        let workspace = WorkspaceStore(agentApprovalSettings: settings, chatApprovalPreferences: preferences)
        let codex = NativeCodexSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        workspace.bindChatModels(fixture.selection, local: fixture.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(fixture.library)
        try fixture.selection.initializeLibrary(fixture.library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: fixture.a)
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .approveForMe,
                       "A Full access default cannot confirm an unconfirmed chat")
        workspace.chooseChatApprovalMode(.fullAccess, paneID: paneID, threadID: fixture.a,
                                        selectionGeneration: chat.selectionGeneration)
        workspace.confirmFullAccess(try XCTUnwrap(workspace.pendingFullAccessConfirmation))
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .fullAccess)

        try fixture.selection.updateCatalog([.init(id: "model-b", displayName: "Model B")], for: .litellm,
                                            routeID: fixture.local.catalogRouteID(for: .litellm))
        try fixture.selection.selectModel("model-b", local: fixture.local, chat: fixture.key(fixture.a))
        XCTAssertEqual(try workspace.currentChatConfiguration(paneID: paneID).provider.modelId, "model-b")
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .fullAccess)
        XCTAssertTrue(preferences.hasConfirmedFullAccess(for: fixture.key(fixture.a)))
        chat.select(threadID: fixture.b)
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .approveForMe)
        XCTAssertFalse(preferences.hasConfirmedFullAccess(for: fixture.key(fixture.b)))
        _ = await workspace.finishNativeClose()?.value

        let reopenedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let restoredSettings = NativeAgentApprovalSettings(defaults: reopenedDefaults)
        XCTAssertEqual(restoredSettings.mode, .fullAccess)
        let restoredPreferences = NativeChatApprovalPreferences(defaults: reopenedDefaults)
        let restored = WorkspaceStore(agentApprovalSettings: restoredSettings, chatApprovalPreferences: restoredPreferences)
        restored.bindChatLibrary(fixture.library)
        let restoredPane = try XCTUnwrap(restored.layout.panes.first { $0.kind == .chat }?.id)
        let restoredChat = try XCTUnwrap(restored.chatStore(for: restoredPane))
        restoredChat.select(threadID: fixture.a)
        XCTAssertEqual(restored.chatApprovalMode(for: restoredPane), .fullAccess)
        restored.chooseChatApprovalMode(.fullAccess, paneID: restoredPane, threadID: fixture.a,
                                       selectionGeneration: restoredChat.selectionGeneration)
        XCTAssertNil(restored.pendingFullAccessConfirmation, "The same confirmed chat must not re-prompt")
        restoredChat.select(threadID: fixture.b)
        XCTAssertEqual(restored.chatApprovalMode(for: restoredPane), .approveForMe)
        restored.chooseChatApprovalMode(.fullAccess, paneID: restoredPane, threadID: fixture.b,
                                       selectionGeneration: restoredChat.selectionGeneration)
        XCTAssertNotNil(restored.pendingFullAccessConfirmation, "A sibling still needs its own confirmation")
        restored.cancelFullAccessConfirmation()
        XCTAssertFalse(restoredPreferences.hasConfirmedFullAccess(for: fixture.key(fixture.b)))
        XCTAssertFalse(restored.agentAccess(for: restoredPane).allowsEditing)
        XCTAssertFalse(restored.agentAccess(for: restoredPane).allowsCommands)
        _ = await restored.finishNativeClose()?.value
    }

    func testWarningCapturedForAnotherChatCannotPersistConfirmation() async throws {
        let fixture = try await PerChatSelectionFixture.make()
        defer { fixture.remove() }
        let preferences = NativeChatApprovalPreferences()
        let workspace = WorkspaceStore(chatApprovalPreferences: preferences)
        workspace.bindChatLibrary(fixture.library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: fixture.a)
        workspace.chooseChatApprovalMode(.fullAccess, paneID: paneID, threadID: fixture.a,
                                        selectionGeneration: chat.selectionGeneration)
        let stale = try XCTUnwrap(workspace.pendingFullAccessConfirmation)
        chat.select(threadID: fixture.b)
        workspace.confirmFullAccess(stale)
        XCTAssertNil(workspace.pendingFullAccessConfirmation)
        for key in [fixture.key(fixture.a), fixture.key(fixture.b)] {
            XCTAssertFalse(preferences.hasConfirmedFullAccess(for: key))
            XCTAssertNil(preferences.selection(for: key))
        }
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .askForApproval)
        _ = await workspace.finishNativeClose()?.value
    }
}
