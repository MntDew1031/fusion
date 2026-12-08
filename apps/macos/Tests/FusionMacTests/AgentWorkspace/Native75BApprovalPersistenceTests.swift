import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Synthetic preferences and chats only. No provider or installed profile is opened.
@MainActor
final class Native75BApprovalPersistenceTests: XCTestCase {
    func testMissingOrInvalidSelectionNeverRevivesHistoricalFullAccess() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.dispose() }
        NativeAgentApprovalSettings(defaults: fixture.defaults).setMode(.fullAccess)
        for storedMode in [nil, "unrecognized-mode"] as [String?] {
            let preferences = NativeChatApprovalPreferences(defaults: fixture.defaults)
            preferences.confirmFullAccess(for: fixture.key)
            preferences.select(.approveForMe, for: fixture.key)
            // Recovery may retain the old warning acknowledgement without a
            // readable current selection. That is not a new Full access choice.
            fixture.defaults.set(storedMode, forKey: fixture.selectionKey)
            let workspace = fixture.workspace()
            let pane = fixture.pane(workspace)
            XCTAssertTrue(workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: fixture.key))
            XCTAssertNil(workspace.chatApprovalPreferences.selection(for: fixture.key))
            XCTAssertEqual(workspace.chatApprovalMode(for: pane), .approveForMe,
                           "A default must not revive Full access from historical acknowledgement alone")
            XCTAssertEqual(ChatComposerAccessButtonLabel.displayedTitle(
                mode: workspace.chatApprovalMode(for: pane), effectiveAccessTitle: nil), "Approve for me")
            XCTAssertEqual(workspace.agentAccess(for: pane).approvalMode, .approveForMe)
            XCTAssertFalse(workspace.agentAccess(for: pane).allowsEditing)
            XCTAssertFalse(workspace.agentAccess(for: pane).allowsCommands)
            _ = await workspace.finishNativeClose()?.value
        }
    }

    func testExplicitApproveOverridesPriorFullAcrossFreshStoresAndChatSwitching() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.dispose() }
        NativeAgentApprovalSettings(defaults: fixture.defaults).setMode(.fullAccess)
        NativeChatApprovalPreferences(defaults: fixture.defaults).confirmFullAccess(for: fixture.key)
        let workspace = fixture.workspace()
        let pane = fixture.pane(workspace)
        let chat = try XCTUnwrap(workspace.chatStore(for: pane))
        XCTAssertEqual(workspace.chatApprovalMode(for: pane), .fullAccess)
        workspace.chooseChatApprovalMode(.approveForMe, paneID: pane, threadID: fixture.threadID,
            selectionGeneration: chat.selectionGeneration)
        XCTAssertEqual(workspace.chatApprovalMode(for: pane), .approveForMe)
        XCTAssertEqual(fixture.defaults.string(forKey: fixture.selectionKey), "approveForMe")
        XCTAssertNil(workspace.pendingFullAccessConfirmation)
        _ = await workspace.finishNativeClose()?.value

        let reopened = fixture.workspace()
        let reopenedPane = fixture.pane(reopened)
        let reopenedChat = try XCTUnwrap(reopened.chatStore(for: reopenedPane))
        XCTAssertEqual(reopened.chatApprovalMode(for: reopenedPane), .approveForMe)
        XCTAssertTrue(reopened.chatApprovalPreferences.hasConfirmedFullAccess(for: fixture.key),
                      "Historical confirmation may remain, but cannot override the restricted selection")
        reopenedChat.select(threadID: fixture.siblingID)
        XCTAssertEqual(reopened.chatApprovalMode(for: reopenedPane), .approveForMe)
        XCTAssertFalse(reopened.chatApprovalPreferences.hasConfirmedFullAccess(for: fixture.siblingKey))
        reopenedChat.select(threadID: fixture.threadID)
        XCTAssertEqual(ChatComposerAccessButtonLabel.displayedTitle(
            mode: reopened.chatApprovalMode(for: reopenedPane), effectiveAccessTitle: nil), "Approve for me")
        XCTAssertFalse(reopened.agentAccess(for: reopenedPane).allowsEditing)
        XCTAssertFalse(reopened.agentAccess(for: reopenedPane).allowsCommands)
        _ = await reopened.finishNativeClose()?.value
    }

    func testApproveSelectionInvalidatesPendingFullConfirmationAcrossRestart() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.dispose() }
        let workspace = fixture.workspace()
        let pane = fixture.pane(workspace)
        let chat = try XCTUnwrap(workspace.chatStore(for: pane))
        workspace.chooseChatApprovalMode(.fullAccess, paneID: pane, threadID: fixture.threadID,
            selectionGeneration: chat.selectionGeneration)
        let stale = try XCTUnwrap(workspace.pendingFullAccessConfirmation)
        workspace.chooseChatApprovalMode(.approveForMe, paneID: pane, threadID: fixture.threadID,
            selectionGeneration: chat.selectionGeneration)
        workspace.confirmFullAccess(stale)
        XCTAssertEqual(workspace.chatApprovalMode(for: pane), .approveForMe)
        XCTAssertFalse(workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: fixture.key))
        XCTAssertNil(workspace.pendingFullAccessConfirmation)
        _ = await workspace.finishNativeClose()?.value

        let reopened = fixture.workspace()
        XCTAssertEqual(reopened.chatApprovalMode(for: fixture.pane(reopened)), .approveForMe)
        XCTAssertFalse(reopened.chatApprovalPreferences.hasConfirmedFullAccess(for: fixture.key))
        _ = await reopened.finishNativeClose()?.value
    }

    @MainActor private struct Fixture {
        let suite: String
        let defaults: UserDefaults
        let library: NativeChatLibraryService
        let threadID: UUID
        let siblingID: UUID
        var key: NativeChatModelSelectionKey { .init(ownerID: library.ownerID, threadID: threadID) }
        var siblingKey: NativeChatModelSelectionKey { .init(ownerID: library.ownerID, threadID: siblingID) }
        var selectionKey: String { "fusion.native.chatApprovalMode.v1.\(key.owner).\(key.thread)" }

        static func make() async throws -> Self {
            let suite = "FusionMacTests.Approval75B." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let owner = LocalProfileID()
            let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
                storage: NativeChatThreadMemoryStorage())
            await library.load()
            let thread = try await library.createThread()
            let sibling = try await library.createThread()
            return .init(suite: suite, defaults: defaults, library: library,
                         threadID: thread.id, siblingID: sibling.id)
        }

        func workspace() -> WorkspaceStore {
            let result = WorkspaceStore(agentApprovalSettings: NativeAgentApprovalSettings(defaults: defaults),
                chatApprovalPreferences: NativeChatApprovalPreferences(defaults: defaults))
            result.bindChatLibrary(library)
            result.chatStore(for: pane(result))?.select(threadID: threadID)
            return result
        }

        func pane(_ workspace: WorkspaceStore) -> UUID { workspace.layout.workPanel.primaryPaneID }
        func dispose() { defaults.removePersistentDomain(forName: suite) }
    }
}
