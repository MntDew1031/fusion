import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceModelKeyboardRoutingTests: XCTestCase {
    private func makeWorkspace() async throws -> (WorkspaceStore, PerChatSelectionFixture) {
        let fixture = try await PerChatSelectionFixture.make()
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        let codex = NativeCodexSubscriptionStore(
            factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        let claude = NativeClaudeSubscriptionStore(
            factory: { throw NativeModelConnectionError.notConfigured }, openBrowser: { _ in false })
        workspace.bindChatModels(fixture.selection, local: fixture.local, codex: codex, claude: claude)
        workspace.bindChatLibrary(fixture.library)
        return (workspace, fixture)
    }

    func testRequestTargetsOnlyFocusedVisibleChatAndDoesNotChangeModelChoice() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        let firstID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let first = try XCTUnwrap(workspace.chatStore(for: firstID))
        first.select(threadID: fixture.a)
        workspace.add(.chat)
        let secondID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat && $0.id != firstID }?.id)
        let second = try XCTUnwrap(workspace.chatStore(for: secondID))
        second.select(threadID: fixture.b)
        workspace.focus(secondID)
        let beforeA = fixture.selection.choices(for: fixture.key(fixture.a))?.revision
        let beforeB = fixture.selection.choices(for: fixture.key(fixture.b))?.revision

        XCTAssertTrue(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        let request = try XCTUnwrap(workspace.chatModelChooserRequest)
        XCTAssertEqual(request.paneID, secondID)
        XCTAssertEqual(request.threadID, fixture.b)
        XCTAssertEqual(request.selectionGeneration, second.selectionGeneration)
        XCTAssertTrue(workspace.admitsChatModelChooserRequest(request, paneID: secondID, chat: second))
        XCTAssertFalse(workspace.admitsChatModelChooserRequest(request, paneID: firstID, chat: first))
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.a))?.revision, beforeA)
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.b))?.revision, beforeB)

        workspace.requestFocusedChatModelChooser()
        let newer = try XCTUnwrap(workspace.chatModelChooserRequest)
        XCTAssertNotEqual(newer.requestID, request.requestID)
        workspace.retireChatModelChooserRequest(request.requestID)
        XCTAssertEqual(workspace.chatModelChooserRequest, newer)
        workspace.retireChatModelChooserRequest(newer.requestID)
        XCTAssertNil(workspace.chatModelChooserRequest)
        _ = await workspace.finishNativeClose()?.value
    }

    func testFocusAndThreadTransitionsRetireRequestWithoutReplayingOldOwner() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: fixture.a)
        workspace.focus(paneID)
        workspace.requestFocusedChatModelChooser()
        let old = try XCTUnwrap(workspace.chatModelChooserRequest)

        chat.select(threadID: fixture.b)
        XCTAssertNil(workspace.chatModelChooserRequest)
        XCTAssertFalse(workspace.admitsChatModelChooserRequest(old, paneID: paneID, chat: chat))
        chat.select(threadID: fixture.a)
        XCTAssertFalse(workspace.admitsChatModelChooserRequest(old, paneID: paneID, chat: chat),
                       "Returning to the same chat cannot revive a previous keyboard request")

        workspace.requestFocusedChatModelChooser()
        XCTAssertNotNil(workspace.chatModelChooserRequest)
        workspace.add(.code)
        XCTAssertNil(workspace.chatModelChooserRequest)
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)

        workspace.focus(paneID)
        workspace.requestFocusedChatModelChooser()
        let beforeMemory = try XCTUnwrap(workspace.chatModelChooserRequest)
        workspace.select(.memory)
        XCTAssertNil(workspace.chatModelChooserRequest)
        workspace.select(.chat)
        XCTAssertFalse(workspace.admitsChatModelChooserRequest(beforeMemory, paneID: paneID, chat: chat))

        workspace.requestFocusedChatModelChooser()
        XCTAssertNotNil(workspace.chatModelChooserRequest)
        workspace.setWorkPanelCompactMode(true)
        XCTAssertNil(workspace.chatModelChooserRequest)
        _ = await workspace.finishNativeClose()?.value
    }

    func testModalCompositionAndClosedWorkspaceRefuseKeyboardChooser() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: fixture.a)
        workspace.focus(paneID)

        workspace.nativeCompositionIsClear = { false }
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
        workspace.nativeCompositionIsClear = { true }

        workspace.requestFocusedChatModelChooser()
        XCTAssertNotNil(workspace.chatModelChooserRequest)
        workspace.requestChatRename(threadID: fixture.a)
        XCTAssertTrue(workspace.hasPendingConfirmation)
        XCTAssertNil(workspace.chatModelChooserRequest)
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
        workspace.cancelChatRename()

        workspace.quickOpen.isPresented = true
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
        workspace.quickOpen.isPresented = false

        _ = await workspace.finishNativeClose()?.value
        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
    }

    func testUnboundModelSelectionCannotLeaveADeferredOpenRequest() async throws {
        let fixture = try await PerChatSelectionFixture.make()
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(fixture.library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        workspace.chatStore(for: paneID)?.select(threadID: fixture.a)
        workspace.focus(paneID)

        XCTAssertFalse(workspace.canChooseFocusedChatModel)
        workspace.requestFocusedChatModelChooser()
        XCTAssertNil(workspace.chatModelChooserRequest)
        _ = await workspace.finishNativeClose()?.value
    }
}
