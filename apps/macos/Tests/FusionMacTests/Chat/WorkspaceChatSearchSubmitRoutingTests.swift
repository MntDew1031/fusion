import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceChatSearchSubmitRoutingTests: XCTestCase {
    private func makeWorkspace() async throws -> (WorkspaceStore, PerChatSelectionFixture) {
        let fixture = try await PerChatSelectionFixture.make()
        try fixture.selection.initializeLibrary(fixture.library)
        let first = try XCTUnwrap(fixture.library.thread(id: fixture.a))
        let second = try XCTUnwrap(fixture.library.thread(id: fixture.b))
        _ = try await fixture.library.rename(threadID: first.id, expectedRevision: first.revision,
                                             title: "Keyboard source")
        _ = try await fixture.library.rename(threadID: second.id, expectedRevision: second.revision,
                                             title: "Keyboard prerequisites")
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(fixture.library)
        workspace.selectChat(threadID: fixture.a)
        return (workspace, fixture)
    }

    func testReturnOpensOnlyUniqueCurrentResultThroughExistingSelection() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        let paneID = workspace.layout.focusedPaneID
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.draft = "Retained draft 👩‍💻"
        let threads = fixture.library.threads
        let firstChoice = fixture.selection.choices(for: fixture.key(fixture.a))
        let secondChoice = fixture.selection.choices(for: fixture.key(fixture.b))

        workspace.chatSearchQuery = "  prerequisites  "
        XCTAssertEqual(workspace.recentChats.map(\.id), [fixture.b])
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.b)
        XCTAssertEqual(chat.draft, "", "The destination must not borrow the source draft")
        chat.draft = "Destination draft 日本語"
        workspace.chatSearchQuery = "source"
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a)
        XCTAssertEqual(chat.draft, "Retained draft 👩‍💻")
        workspace.chatSearchQuery = "  prerequisites  "
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.b)
        XCTAssertEqual(chat.draft, "Destination draft 日本語")
        XCTAssertEqual(workspace.chatSearchQuery, "  prerequisites  ")
        XCTAssertEqual(fixture.library.threads, threads, "Search activation must not edit messages or titles")
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.a)), firstChoice)
        XCTAssertEqual(fixture.selection.choices(for: fixture.key(fixture.b)), secondChoice)
        _ = await workspace.finishNativeClose()?.value
    }

    func testEmptyMultipleMissingAndChangedResultsNeverSelect() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        for query in ["", "   ", "Keyboard", "never present"] {
            workspace.chatSearchQuery = query
            workspace.openUniqueChatSearchResult()
            XCTAssertEqual(workspace.focusedChatThreadID, fixture.a, "Query \(query) must not select")
        }
        workspace.chatSearchQuery = "prerequisites"
        let current = try XCTUnwrap(fixture.library.thread(id: fixture.b))
        _ = try await fixture.library.rename(threadID: current.id, expectedRevision: current.revision,
                                             title: "Renamed after search")
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a, "Return must recompute current results")
        _ = await workspace.finishNativeClose()?.value
    }

    func testModalQuickOpenCompositionAndClosedWorkspaceRefuseSelection() async throws {
        let (workspace, fixture) = try await makeWorkspace()
        workspace.chatSearchQuery = "prerequisites"
        workspace.nativeCompositionIsClear = { false }
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a)
        workspace.nativeCompositionIsClear = { true }
        workspace.quickOpen.isPresented = true
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a)
        workspace.quickOpen.isPresented = false
        workspace.requestChatRename(threadID: fixture.a)
        XCTAssertTrue(workspace.hasPendingConfirmation)
        workspace.openUniqueChatSearchResult()
        XCTAssertEqual(workspace.focusedChatThreadID, fixture.a)
        workspace.cancelChatRename()
        _ = await workspace.finishNativeClose()?.value
        workspace.openUniqueChatSearchResult()
        XCTAssertNotEqual(workspace.focusedChatThreadID, fixture.b)
    }
}
