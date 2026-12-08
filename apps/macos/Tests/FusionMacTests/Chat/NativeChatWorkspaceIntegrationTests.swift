import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatWorkspaceIntegrationTests: XCTestCase {
    func testFirstFrameSendAndCommandFailClosedUntilDurableLibraryIsBound() async throws {
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.draft = "Must never use the ephemeral path"

        XCTAssertFalse(chat.canSend)
        XCTAssertFalse(workspace.canSendFocusedChat)
        XCTAssertFalse(chat.send())
        XCTAssertTrue(chat.messages.isEmpty)

        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()
        workspace.bindChatLibrary(library)

        XCTAssertEqual(chat.selectedThreadID, thread.id)
        XCTAssertTrue(chat.canSend)
        XCTAssertTrue(workspace.canSendFocusedChat)
    }

    func testDuplicateChatPanesOwnDistinctSessionsAndClosingRetiresOnlyItsSession() throws {
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        let firstID = try XCTUnwrap(workspace.layout.panes.first?.id)
        let first = try XCTUnwrap(workspace.chatStore(for: firstID))

        workspace.add(.chat)
        let secondID = try XCTUnwrap(workspace.layout.panes.last?.id)
        let second = try XCTUnwrap(workspace.chatStore(for: secondID))
        XCTAssertFalse(first === second)

        workspace.requestClose(firstID)
        XCTAssertEqual(first.state, .closed)
        XCTAssertEqual(second.state, .idle)
        XCTAssertNil(workspace.chatStore(for: firstID))
        XCTAssertTrue(workspace.chatStore(for: secondID) === second)
    }

    func testClosingWindowRetiresEveryChatSession() throws {
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.add(.chat)
        let sessions = try workspace.layout.panes
            .filter { $0.kind == .chat }
            .map { try XCTUnwrap(workspace.chatStore(for: $0.id)) }

        _ = workspace.finishNativeClose()

        XCTAssertTrue(sessions.allSatisfy { $0.state == .closed })
        XCTAssertTrue(workspace.isClosed)
    }

    func testCreateSelectAndSearchTargetFocusedChatWithoutSharingPaneDrafts() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let firstPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.createChat()
        try await eventually { workspace.chatStore(for: firstPaneID)?.selectedThreadID != nil }
        let firstThreadID = try XCTUnwrap(workspace.chatStore(for: firstPaneID)?.selectedThreadID)
        let firstThread = try XCTUnwrap(library.thread(id: firstThreadID))

        let secondThread = try await library.createThread()
        workspace.add(.chat)
        let secondPaneID = try XCTUnwrap(workspace.layout.panes.last?.id)
        workspace.focus(firstPaneID); workspace.selectChat(threadID: firstThread.id)
        workspace.drafts[firstPaneID] = "first draft"
        workspace.chatStore(for: firstPaneID)?.draft = "first draft"
        workspace.focus(secondPaneID); workspace.selectChat(threadID: secondThread.id)
        workspace.drafts[secondPaneID] = "second draft"
        workspace.chatStore(for: secondPaneID)?.draft = "second draft"

        XCTAssertEqual(workspace.chatStore(for: firstPaneID)?.selectedThreadID, firstThread.id)
        XCTAssertEqual(workspace.chatStore(for: secondPaneID)?.selectedThreadID, secondThread.id)
        XCTAssertEqual(workspace.drafts[firstPaneID], "first draft")
        XCTAssertEqual(workspace.drafts[secondPaneID], "second draft")

        let generation = library.generation
        workspace.chatSearchQuery = secondThread.title.uppercased()
        XCTAssertEqual(workspace.recentChats.map(\.id), [secondThread.id, firstThread.id])
        workspace.chatSearchQuery = "never-present"
        XCTAssertTrue(workspace.recentChats.isEmpty)
        workspace.chatSearchQuery = ""
        XCTAssertEqual(workspace.focusedChatThreadID, secondThread.id)
        XCTAssertEqual(library.generation, generation, "Search mutated the library")
    }

    func testNewChatReusesCurrentUntouchedEmptyConversation() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)

        workspace.createChat()
        try await eventually { workspace.focusedChatThreadID != nil }
        let firstID = try XCTUnwrap(workspace.focusedChatThreadID)
        workspace.createChat()
        await Task.yield()

        XCTAssertEqual(workspace.focusedChatThreadID, firstID)
        XCTAssertEqual(library.threads.map(\.id), [firstID])
    }

    func testDelayedNewChatDoesNotReplaceLaterSelectionOrLeaveOrphan() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: first.id)

        workspace.createChat()
        workspace.selectChat(threadID: second.id)
        try await eventually { !workspace.hasPendingChatCreation }

        XCTAssertEqual(workspace.focusedChatThreadID, second.id)
        XCTAssertEqual(Set(library.threads.map(\.id)), [first.id, second.id])
    }

    func testLeavingUntouchedNewChatRemovesItsDurableRow() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let existing = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)

        workspace.createChat()
        try await eventually { workspace.focusedChatThreadID != existing.id }
        let emptyID = try XCTUnwrap(workspace.focusedChatThreadID)
        workspace.selectChat(threadID: existing.id)

        try await eventually { library.thread(id: emptyID) == nil }
        XCTAssertNotNil(library.thread(id: existing.id))
    }

    func testLeavingNewChatWithDraftKeepsItsDurableRow() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let existing = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)

        workspace.createChat()
        try await eventually { workspace.focusedChatThreadID != existing.id }
        let draftedID = try XCTUnwrap(workspace.focusedChatThreadID)
        workspace.chatStore(for: workspace.layout.focusedPaneID)?.draft = "Unsent question"
        workspace.selectChat(threadID: existing.id)
        await Task.yield()

        XCTAssertNotNil(library.thread(id: draftedID))
        workspace.selectChat(threadID: draftedID)
        XCTAssertEqual(workspace.chatStore(for: workspace.layout.focusedPaneID)?.draft, "Unsent question")
    }

    func testLeavingNewChatWithAttachmentKeepsRowAndRestoresAttachment() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage())
        await library.load()
        let existing = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        workspace.createChat()
        try await eventually { workspace.focusedChatThreadID != existing.id }
        let attachedID = try XCTUnwrap(workspace.focusedChatThreadID)
        let chat = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        let attachments = try NativeComposerAttachment.admittingProjectText(name: "context.txt",
            bytes: Data("Review me".utf8), existing: [])
        chat.replaceComposerAttachments(attachments, generation: chat.selectionGeneration)

        workspace.selectChat(threadID: existing.id)
        await Task.yield()
        XCTAssertNotNil(library.thread(id: attachedID))
        XCTAssertTrue(workspace.chatStore(for: workspace.layout.focusedPaneID)?.composerAttachments.isEmpty == true)
        workspace.selectChat(threadID: attachedID)
        XCTAssertEqual(workspace.chatStore(for: workspace.layout.focusedPaneID)?.composerAttachments, attachments)
    }

    func testAttachmentOnlySendTransfersFreshMarkerAndDoesNotRestoreConsumedAttachment() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let existing = try await library.createThread()
        let gate = WorkspaceAsyncGate()
        await gate.release()
        let runtime = WorkspaceGatedRuntime(cancellationGate: gate)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        workspace.createChat()
        try await eventually { workspace.focusedChatThreadID != existing.id }
        let sentID = try XCTUnwrap(workspace.focusedChatThreadID)
        let chat = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        let attachments = try NativeComposerAttachment.admittingProjectText(name: "context.txt",
            bytes: Data("Review me".utf8), existing: [])
        chat.replaceComposerAttachments(attachments, generation: chat.selectionGeneration)

        XCTAssertTrue(chat.send())
        let request = try await runtime.nextRequest()
        XCTAssertEqual(request.attachments.first?.bytes, Data("Review me".utf8))
        await runtime.emit(.completed(text: "Reviewed", finishReason: "stop", usage: nil),
            requestID: request.requestID)
        try await eventually { library.thread(id: sentID)?.messages.count == 2 }
        try await eventually { chat.composerAttachments.isEmpty }

        workspace.selectChat(threadID: existing.id)
        workspace.selectChat(threadID: sentID)
        XCTAssertTrue(workspace.chatStore(for: workspace.layout.focusedPaneID)?.composerAttachments.isEmpty == true)
        XCTAssertNotNil(library.thread(id: sentID))
    }

    func testProjectComposeUsesExactRowAssociationWithoutGrantingFolderAccess() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let first = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "test")
        let second = try NativeChatProjectReference(key: String(repeating: "b", count: 64), displayName: "test")
        let existing = try await library.createThread(project: first)
        workspace.selectChat(threadID: existing.id)

        workspace.createChat(in: second)

        try await eventually { workspace.focusedChatThreadID != existing.id }
        let created = try XCTUnwrap(library.thread(id: XCTUnwrap(workspace.focusedChatThreadID)))
        XCTAssertEqual(created.project, second)
        XCTAssertEqual(library.thread(id: existing.id)?.project, first)
        XCTAssertEqual(library.threads.count, 2)
        XCTAssertNil(workspace.selectedChatProject, "Creating an association must not grant folder access")
        XCTAssertFalse(workspace.chatProjectMatchesSelection(paneID: workspace.layout.focusedPaneID))
    }

    func testProjectComposeDoesNotRefocusChatAfterNavigationChangesDuringCreation() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let existing = try await library.createThread()
        workspace.selectChat(threadID: existing.id)
        let chatPaneID = workspace.layout.focusedPaneID
        let project = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "test")

        workspace.createChat(in: project)
        workspace.add(.code)
        let codePaneID = workspace.layout.focusedPaneID
        try await eventually { !workspace.hasPendingChatCreation }

        XCTAssertEqual(workspace.layout.focusedPaneID, codePaneID)
        XCTAssertEqual(workspace.chatStore(for: chatPaneID)?.selectedThreadID, existing.id)
        XCTAssertTrue(library.threads.filter { $0.project == project }.isEmpty,
            "Stale New Chat must leave no empty row")
    }

    func testProjectComposePreservesLaterChatSelectionInSamePane() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let first = try await library.createThread()
        let second = try await library.createThread()
        workspace.selectChat(threadID: first.id)
        let project = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "test")

        workspace.createChat(in: project)
        workspace.selectChat(threadID: second.id)
        try await eventually { !workspace.hasPendingChatCreation }

        XCTAssertEqual(workspace.focusedChatThreadID, second.id)
        XCTAssertTrue(library.threads.filter { $0.project == project }.isEmpty,
            "Later selection must not leave a stale empty row")
    }

    func testProjectComposeRefusesCreationWhileChatConfirmationIsPending() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let existing = try await library.createThread()
        workspace.selectChat(threadID: existing.id)
        workspace.requestChatDelete(threadID: existing.id)
        let project = try NativeChatProjectReference(key: String(repeating: "a", count: 64), displayName: "test")

        workspace.createChat(in: project)
        await Task.yield()

        XCTAssertEqual(library.threads.map(\.id), [existing.id])
        XCTAssertEqual(workspace.focusedChatThreadID, existing.id)
    }

    func testExplicitCreateChatUsesEmptyPrimaryWhileSecondaryRemainsFocused() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let primaryPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.add(.chat)
        let secondaryPaneID = try XCTUnwrap(workspace.layout.panes.last?.id)
        let secondaryThread = try await library.createThread()
        workspace.selectChat(threadID: secondaryThread.id)
        workspace.drafts[secondaryPaneID] = "Secondary draft remains here"
        XCTAssertEqual(workspace.layout.focusedPaneID, secondaryPaneID)
        XCTAssertNil(workspace.chatStore(for: primaryPaneID)?.selectedThreadID)

        workspace.createChat(in: primaryPaneID)

        try await eventually { workspace.chatStore(for: primaryPaneID)?.selectedThreadID != nil }
        let primaryThreadID = try XCTUnwrap(workspace.chatStore(for: primaryPaneID)?.selectedThreadID)
        XCTAssertNotEqual(primaryThreadID, secondaryThread.id)
        XCTAssertEqual(workspace.layout.focusedPaneID, primaryPaneID)
        XCTAssertEqual(workspace.chatStore(for: secondaryPaneID)?.selectedThreadID, secondaryThread.id)
        XCTAssertEqual(workspace.chatStore(for: secondaryPaneID)?.draft, "Secondary draft remains here")
        XCTAssertEqual(workspace.drafts[secondaryPaneID], "Secondary draft remains here")
    }

    func testExplicitCreateChatUsesVisibleSecondaryWhilePrimaryIsFocused() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let primaryPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.add(.chat)
        let secondaryPaneID = try XCTUnwrap(workspace.layout.panes.last?.id)
        workspace.focus(primaryPaneID)
        XCTAssertTrue(workspace.isPaneVisible(secondaryPaneID))

        workspace.createChat(in: secondaryPaneID)

        try await eventually { workspace.chatStore(for: secondaryPaneID)?.selectedThreadID != nil }
        let secondaryThreadID = try XCTUnwrap(workspace.chatStore(for: secondaryPaneID)?.selectedThreadID)
        XCTAssertNotNil(library.thread(id: secondaryThreadID))
        XCTAssertNil(workspace.chatStore(for: primaryPaneID)?.selectedThreadID)
        XCTAssertEqual(workspace.layout.focusedPaneID, secondaryPaneID)
    }

    func testExplicitCreateChatRejectsInvalidHiddenAndNonChatTargetsWithoutChangingFocus() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let primaryPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.add(.chat)
        let secondaryPaneID = try XCTUnwrap(workspace.layout.panes.last?.id)
        workspace.add(.code)
        let codePaneID = try XCTUnwrap(workspace.layout.panes.last?.id)
        let countBeforeRejectedRequests = library.threads.count

        XCTAssertTrue(workspace.isPaneVisible(codePaneID))
        XCTAssertEqual(workspace.layout.focusedPaneID, codePaneID)
        workspace.createChat(in: UUID())
        await Task.yield()
        XCTAssertEqual(library.threads.count, countBeforeRejectedRequests)
        XCTAssertEqual(workspace.layout.focusedPaneID, codePaneID)

        workspace.createChat(in: codePaneID)
        await Task.yield()
        XCTAssertEqual(library.threads.count, countBeforeRejectedRequests)
        XCTAssertEqual(workspace.layout.focusedPaneID, codePaneID)

        workspace.focus(secondaryPaneID)
        workspace.setPanelCollapsed(true)
        XCTAssertFalse(workspace.isPaneVisible(secondaryPaneID))
        XCTAssertEqual(workspace.layout.focusedPaneID, primaryPaneID)
        workspace.createChat(in: secondaryPaneID)
        await Task.yield()
        XCTAssertEqual(library.threads.count, countBeforeRejectedRequests)
        XCTAssertEqual(workspace.layout.focusedPaneID, primaryPaneID)
    }

    func testWorkspaceRenameAndExactDeletePresentationIntentsAreIdentityBound() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        XCTAssertTrue(workspace.canManageFocusedChat)

        workspace.add(.code)
        XCTAssertFalse(workspace.canManageFocusedChat, "Chat commands followed a non-Chat focused pane")
        workspace.focus(try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id))
        XCTAssertTrue(workspace.canManageFocusedChat)

        workspace.requestChatRename(threadID: thread.id)
        let rename = try XCTUnwrap(workspace.pendingChatRename)
        XCTAssertFalse(workspace.canManageFocusedChat, "Chat mutation commands remained enabled during confirmation")
        workspace.chatRenameDraft = "Renamed in Sidebar"
        workspace.confirmChatRename(UUID())
        XCTAssertEqual(workspace.pendingChatRename?.id, rename.id, "Foreign dialog callback consumed rename")
        workspace.confirmChatRename(rename.id)
        try await eventually { library.thread(id: thread.id)?.title == "Renamed in Sidebar" }

        workspace.requestChatDelete(threadID: thread.id)
        let deletion = try XCTUnwrap(workspace.pendingChatDelete)
        workspace.confirmChatDelete(UUID())
        XCTAssertEqual(workspace.pendingChatDelete?.id, deletion.id, "Foreign dialog callback consumed delete")
        workspace.confirmChatDelete(deletion.id)
        try await eventually { library.thread(id: thread.id) == nil }
        XCTAssertNil(workspace.chatStore(for: workspace.layout.focusedPaneID)?.selectedThreadID)
    }

    func testBulkDeleteConfirmsSelectedChatsAndClearsSelectionAfterEveryDurableDelete() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let first = try await library.createThread()
        let second = try await library.createThread()
        let survivor = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)

        workspace.beginChatSelection()
        workspace.toggleChatSelection(threadID: first.id)
        workspace.toggleChatSelection(threadID: second.id)
        XCTAssertTrue(workspace.isSelectingChats)
        XCTAssertEqual(workspace.selectedChatIDs, [first.id, second.id])
        XCTAssertTrue(workspace.canRequestBulkChatDelete)

        workspace.requestBulkChatDelete()
        let confirmation = try XCTUnwrap(workspace.pendingBulkChatDelete)
        XCTAssertEqual(Set(confirmation.selections.map(\.threadID)), [first.id, second.id])
        workspace.confirmBulkChatDelete(confirmation.id)

        try await eventually {
            library.thread(id: first.id) == nil && library.thread(id: second.id) == nil &&
            workspace.chatDeletionProgress == nil
        }
        XCTAssertNotNil(library.thread(id: survivor.id))
        XCTAssertFalse(workspace.isSelectingChats)
        XCTAssertTrue(workspace.selectedChatIDs.isEmpty)
        XCTAssertNil(workspace.chatDeletionError)
    }

    func testBulkDeleteRejectsAChangedSelectionBeforeDeletingAnyChat() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let first = try await library.createThread()
        let changed = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)

        workspace.beginChatSelection()
        workspace.toggleChatSelection(threadID: first.id)
        workspace.toggleChatSelection(threadID: changed.id)
        workspace.requestBulkChatDelete()
        let confirmation = try XCTUnwrap(workspace.pendingBulkChatDelete)
        _ = try await library.rename(threadID: changed.id, expectedRevision: changed.revision, title: "Changed elsewhere")

        workspace.confirmBulkChatDelete(confirmation.id)
        XCTAssertNil(workspace.pendingBulkChatDelete)
        XCTAssertNil(workspace.chatDeletionProgress)
        XCTAssertEqual(library.thread(id: first.id)?.id, first.id)
        XCTAssertEqual(library.thread(id: changed.id)?.title, "Changed elsewhere")
        XCTAssertEqual(workspace.selectedChatIDs, [first.id, changed.id])
        XCTAssertNotNil(workspace.chatDeletionError)
    }

    func testBulkDeleteCancelLeavesSelectedChatsAvailableForReview() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let first = try await library.createThread()
        let second = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)

        workspace.beginChatSelection()
        workspace.selectAllVisibleChats()
        XCTAssertEqual(workspace.selectedChatIDs, [first.id, second.id])
        workspace.requestBulkChatDelete()
        let confirmation = try XCTUnwrap(workspace.pendingBulkChatDelete)
        workspace.cancelBulkChatDelete(confirmation.id)

        XCTAssertNil(workspace.pendingBulkChatDelete)
        XCTAssertTrue(workspace.isSelectingChats)
        XCTAssertEqual(workspace.selectedChatIDs, [first.id, second.id])
        XCTAssertNotNil(library.thread(id: first.id))
        XCTAssertNotNil(library.thread(id: second.id))
    }

    func testBulkDeleteDoesNotPresentForAnEmptyOrUnavailableSelection() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)

        workspace.beginChatSelection()
        workspace.requestBulkChatDelete()
        XCTAssertNil(workspace.pendingBulkChatDelete)
        XCTAssertFalse(workspace.canRequestBulkChatDelete)
    }

    func testDeleteRetryClearsOnlyItsOwnErrorAndDismissNeverClearsWorkspaceError() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        workspace.requestChatDelete(threadID: thread.id)
        let stale = try XCTUnwrap(workspace.pendingChatDelete)
        _ = try await library.rename(threadID: thread.id, expectedRevision: thread.revision, title: "Changed elsewhere")
        workspace.confirmChatDelete(stale.id)
        try await eventually { workspace.chatDeletionProgress == nil && workspace.chatDeletionError != nil }
        XCTAssertNotNil(library.thread(id: thread.id))
        XCTAssertNil(workspace.errorMessage)
        workspace.errorMessage = "Newer unrelated error"
        workspace.dismissChatDeletionError()
        XCTAssertNil(workspace.chatDeletionError)
        XCTAssertEqual(workspace.errorMessage, "Newer unrelated error")

        // Reproduce another stale attempt, then retry without dismissing it.
        workspace.requestChatDelete(threadID: thread.id)
        let second = try XCTUnwrap(workspace.pendingChatDelete)
        _ = try await library.rename(threadID: thread.id, expectedRevision: second.threadRevision, title: "Changed again")
        workspace.confirmChatDelete(second.id)
        try await eventually { workspace.chatDeletionProgress == nil && workspace.chatDeletionError != nil }
        workspace.requestChatDelete(threadID: thread.id)
        let fresh = try XCTUnwrap(workspace.pendingChatDelete)
        workspace.confirmChatDelete(fresh.id)
        XCTAssertNil(workspace.chatDeletionError)
        XCTAssertNotNil(workspace.chatDeletionProgress)
        workspace.requestChatDelete(threadID: thread.id)
        XCTAssertNil(workspace.pendingChatDelete)
        try await eventually { library.thread(id: thread.id) == nil && workspace.chatDeletionProgress == nil }
        XCTAssertNil(workspace.chatDeletionError)
        XCTAssertEqual(workspace.errorMessage, "Newer unrelated error")
    }

    func testFailedUserCommitRestoresTheVisibleWorkspaceDraft() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let storage = WorkspaceFailingAppendStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        let thread = try await library.createThread()
        workspace.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        workspace.drafts[paneID] = "Keep this visible prompt"
        XCTAssertEqual(chat.draft, "Keep this visible prompt")
        await storage.failNextAppend()

        XCTAssertTrue(chat.send())
        try await eventually { chat.state == .failed }

        XCTAssertEqual(chat.draft, "Keep this visible prompt")
        XCTAssertEqual(workspace.drafts[paneID], "Keep this visible prompt")
        XCTAssertTrue(chat.messages.isEmpty)
    }

    func testNativeCloseFreezeRejectsLateComposerWritesInPaneAndWorkspace() throws {
        let workspace = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        workspace.nativeCloseIsProtected = { true }
        let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))

        XCTAssertTrue(workspace.requestNativeWindowClose(retry: {}))
        chat.draft = "Late IME callback"

        XCTAssertEqual(chat.draft, "")
        XCTAssertNil(workspace.drafts[paneID])
        _ = workspace.finishNativeClose()
    }

    func testCommandSendRoutesOnlyToTheFocusedChatPane() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let firstThread = try await library.createThread(), secondThread = try await library.createThread()
        let firstRuntime = WorkspaceGatedRuntime(cancellationGate: WorkspaceAsyncGate())
        let secondRuntime = WorkspaceGatedRuntime(cancellationGate: WorkspaceAsyncGate())
        let factory = WorkspaceRuntimeFactory([firstRuntime, secondRuntime])
        let workspace = WorkspaceStore(makeChatRuntime: { factory.make() })
        workspace.bindChatLibrary(library)
        let firstPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.selectChat(threadID: firstThread.id)
        workspace.add(.chat)
        let secondPaneID = try XCTUnwrap(workspace.layout.panes.last?.id)
        workspace.selectChat(threadID: secondThread.id)
        workspace.drafts[firstPaneID] = "First command"
        workspace.drafts[secondPaneID] = "Second command"

        workspace.focus(firstPaneID)
        workspace.sendFocusedChat()
        let firstRequest = try await firstRuntime.nextRequest()
        let secondCountBeforeFocus = await secondRuntime.requestCount()
        XCTAssertEqual(secondCountBeforeFocus, 0)

        workspace.focus(secondPaneID)
        workspace.sendFocusedChat()
        let secondRequest = try await secondRuntime.nextRequest()
        let firstCountAfterSecondSend = await firstRuntime.requestCount()
        XCTAssertEqual(firstCountAfterSecondSend, 1)
        XCTAssertNotEqual(firstRequest.requestID, secondRequest.requestID)

        await secondRuntime.emit(.completed(text: "Second answer", finishReason: nil, usage: nil), requestID: secondRequest.requestID)
        await firstRuntime.emit(.completed(text: "First answer", finishReason: nil, usage: nil), requestID: firstRequest.requestID)
        try await eventually {
            workspace.chatStore(for: firstPaneID)?.state == .idle &&
            workspace.chatStore(for: secondPaneID)?.state == .idle
        }
        XCTAssertEqual(library.thread(id: firstThread.id)?.executions.map(\.executionID), [firstRequest.requestID])
        XCTAssertEqual(library.thread(id: secondThread.id)?.executions.map(\.executionID), [secondRequest.requestID])
        XCTAssertEqual(library.thread(id: firstThread.id)?.executions.map(\.status), [.complete])
        XCTAssertEqual(library.thread(id: secondThread.id)?.executions.map(\.status), [.complete])
    }

    func testSwitchingChatsRejoinsOneRunningReplyWithoutReplay() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let gate = WorkspaceAsyncGate()
        await gate.release()
        let runtime = WorkspaceGatedRuntime(cancellationGate: gate)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.selectChat(threadID: first.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.draft = "Question"
        XCTAssertTrue(chat.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("First "), requestID: request.requestID)
        try await eventually { workspace.chatStore(for: paneID)?.streamingResponse == "First " }

        workspace.selectChat(threadID: second.id)
        await runtime.emit(.delta("second"), requestID: request.requestID)
        workspace.selectChat(threadID: first.id)

        try await eventually { workspace.chatStore(for: paneID)?.streamingResponse == "First second" }
        XCTAssertEqual(library.thread(id: first.id)?.executions.last?.status, .running)
        let count = await runtime.requestCount()
        XCTAssertEqual(count, 1)
        await runtime.emit(.completed(text: "First second", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { workspace.chatStore(for: paneID)?.isRunning == false }
        XCTAssertEqual(workspace.chatStore(for: paneID)?.messages.filter { $0.role == .assistant }.map(\.content), ["First second"])
        XCTAssertEqual(workspace.chatStore(for: paneID)?.streamingResponse, "")
        XCTAssertFalse(try XCTUnwrap(workspace.chatStore(for: paneID)).hasDisplayedStreamingResponse)
        if let close = workspace.finishNativeClose() { await close.value }
    }

    func testClosingPaneOrWindowRetainsReplyAndRejoinsFromAnotherPresentation() async throws {
        for closeWindow in [false, true] {
            let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatThreadMemoryStorage())
            await library.load()
            let thread = try await library.createThread()
            let gate = WorkspaceAsyncGate()
            await gate.release()
            let runtime = WorkspaceGatedRuntime(cancellationGate: gate)
            let workspace = WorkspaceStore(makeChatRuntime: { runtime })
            workspace.bindChatLibrary(library)
            let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
            workspace.selectChat(threadID: thread.id)
            let source = try XCTUnwrap(workspace.chatStore(for: paneID))
            source.draft = "Question"
            XCTAssertTrue(source.send())
            let request = try await runtime.nextRequest()
            await runtime.emit(.delta("Before "), requestID: request.requestID)
            try await eventually { source.streamingResponse == "Before " }
            let reopened: WorkspaceStore
            if closeWindow {
                if let close = workspace.finishNativeClose() { await close.value }
                reopened = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
                reopened.bindChatLibrary(library)
            } else {
                workspace.add(.chat)
                workspace.requestClose(paneID)
                XCTAssertNil(workspace.chatStore(for: paneID))
                reopened = workspace
            }
            XCTAssertTrue(source.isRunning)
            await runtime.emit(.delta("after"), requestID: request.requestID)
            reopened.selectChat(threadID: thread.id)
            let presented = try XCTUnwrap(reopened.chatStore(for: reopened.layout.focusedPaneID))
            XCTAssertFalse(presented === source)
            try await eventually { presented.streamingResponse == "Before after" }
            XCTAssertTrue(presented.isRunning)
            XCTAssertEqual(presented.presentationState, source.state)
            await runtime.emit(.completed(text: "Before after", finishReason: "stop", usage: nil), requestID: request.requestID)
            try await eventually { !presented.isRunning }
            XCTAssertEqual(presented.messages.filter { $0.role == .assistant }.map(\.content), ["Before after"])
            XCTAssertEqual(presented.streamingResponse, "")
            XCTAssertFalse(presented.hasDisplayedStreamingResponse)
            let count = await runtime.requestCount()
            XCTAssertEqual(count, 1)
            if let close = reopened.finishNativeClose() { await close.value }
        }
    }

    func testBackgroundReplyDoesNotShareDraftOrBlockAnotherChatSend() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let gate = WorkspaceAsyncGate()
        await gate.release()
        let firstRuntime = WorkspaceGatedRuntime(cancellationGate: gate)
        let secondRuntime = WorkspaceGatedRuntime(cancellationGate: gate)
        let factory = WorkspaceRuntimeFactory([firstRuntime, secondRuntime])
        let workspace = WorkspaceStore(makeChatRuntime: { factory.make() })
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.selectChat(threadID: first.id)
        let original = try XCTUnwrap(workspace.chatStore(for: paneID))
        original.draft = "First question"
        XCTAssertTrue(original.send())
        let firstRequest = try await firstRuntime.nextRequest()
        original.draft = "First follow-up"
        workspace.selectChat(threadID: second.id)
        let next = try XCTUnwrap(workspace.chatStore(for: paneID))
        XCTAssertTrue(next.draft.isEmpty)
        next.draft = "Second question"
        XCTAssertTrue(next.send())
        let secondRequest = try await secondRuntime.nextRequest()
        workspace.selectChat(threadID: first.id)
        let rejoined = try XCTUnwrap(workspace.chatStore(for: paneID))
        XCTAssertEqual(rejoined.draft, "First follow-up")
        XCTAssertFalse(rejoined.canSend)
        workspace.stopFocusedChat()
        try await eventually { !rejoined.isRunning }
        XCTAssertTrue(next.isRunning, "Stop must target only the rejoined immutable owner")
        await secondRuntime.emit(.completed(text: "Second answer", finishReason: "stop", usage: nil), requestID: secondRequest.requestID)
        try await eventually { library.thread(id: second.id)?.executions.last?.status == .complete }
        XCTAssertEqual(library.thread(id: first.id)?.executions.last?.executionID, firstRequest.requestID)
        if let close = workspace.finishNativeClose() { await close.value }
    }

    func testRetainedCleanupCannotForwardAnotherThreadsOutputOrStop() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let heldCleanup = WorkspaceAsyncGate(), freeCleanup = WorkspaceAsyncGate()
        await freeCleanup.release()
        let firstRuntime = WorkspaceGatedRuntime(cancellationGate: heldCleanup)
        let secondRuntime = WorkspaceGatedRuntime(cancellationGate: freeCleanup)
        let formerFirst = NativeChatPaneStore(paneID: UUID(), runtime: firstRuntime,
            provider: .developerDefault, library: library)
        let secondProducer = NativeChatPaneStore(paneID: UUID(), runtime: secondRuntime,
            provider: .developerDefault, library: library)
        formerFirst.select(threadID: first.id)
        formerFirst.draft = "First question"
        XCTAssertTrue(formerFirst.send())
        _ = try await firstRuntime.nextRequest()
        secondProducer.select(threadID: second.id)
        secondProducer.draft = "Second question"
        XCTAssertTrue(secondProducer.send())
        let secondRequest = try await secondRuntime.nextRequest()
        await secondRuntime.emit(.delta("Second reply"), requestID: secondRequest.requestID)
        try await eventually { secondProducer.streamingResponse == "Second reply" }

        formerFirst.select(threadID: second.id)
        await heldCleanup.waitUntilEntered()
        XCTAssertEqual(library.runtimeCleanupState(threadID: first.id), .pending)
        XCTAssertEqual(formerFirst.streamingResponse, "Second reply")
        let firstObserver = NativeChatPaneStore(paneID: UUID(), runtime: WorkspaceRuntimeStub(),
            provider: .developerDefault, library: library)
        firstObserver.select(threadID: first.id)
        XCTAssertEqual(firstObserver.streamingResponse, "")
        XCTAssertFalse(firstObserver.isRunning)
        firstObserver.cancel()
        XCTAssertEqual(secondProducer.state, .running(requestID: secondRequest.requestID))
        XCTAssertEqual(secondProducer.streamingResponse, "Second reply")

        await heldCleanup.release()
        await secondRuntime.emit(.completed(text: "Second reply", finishReason: "stop", usage: nil),
            requestID: secondRequest.requestID)
        try await eventually { await library.drain() }
        XCTAssertEqual(library.thread(id: first.id)?.executions.last?.status, .cancelled)
        XCTAssertEqual(library.thread(id: second.id)?.executions.last?.status, .complete)
        await firstObserver.retire().value
        await formerFirst.retire().value
        await secondProducer.retire().value
    }

    func testHiddenAttachedReplyRejoinsFromAnotherPaneAndWindow() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let gate = WorkspaceAsyncGate()
        await gate.release()
        let runtime = WorkspaceGatedRuntime(cancellationGate: gate)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        let primaryID = workspace.layout.focusedPaneID
        workspace.add(.chat)
        let sourceID = workspace.layout.focusedPaneID
        let source = try XCTUnwrap(workspace.chatStore(for: sourceID))
        source.draft = "A hidden tab reply"
        XCTAssertTrue(source.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta("First "), requestID: request.requestID)
        try await eventually { source.streamingResponse == "First " }
        workspace.add(.code)
        XCTAssertFalse(workspace.isPaneVisible(sourceID))
        XCTAssertTrue(workspace.chatStore(for: sourceID) === source)
        workspace.focus(primaryID)
        workspace.selectChat(threadID: thread.id)
        let otherPane = try XCTUnwrap(workspace.chatStore(for: primaryID))
        XCTAssertFalse(otherPane === source)
        XCTAssertEqual(otherPane.streamingResponse, "First ")
        XCTAssertTrue(otherPane.isRunning)
        let otherWindow = WorkspaceStore(makeChatRuntime: { WorkspaceRuntimeStub() })
        otherWindow.bindChatLibrary(library)
        otherWindow.selectChat(threadID: thread.id)
        let otherWindowPane = try XCTUnwrap(otherWindow.chatStore(for: otherWindow.layout.focusedPaneID))
        XCTAssertEqual(otherWindowPane.streamingResponse, "First ")
        await runtime.emit(.delta("last"), requestID: request.requestID)
        try await eventually { otherPane.streamingResponse == "First last" && otherWindowPane.streamingResponse == "First last" }
        otherWindow.stopFocusedChat()
        try await eventually { !source.isRunning && !otherPane.isRunning && !otherWindowPane.isRunning }
        XCTAssertEqual(library.thread(id: thread.id)?.executions.last?.status, .cancelled)
        let count = await runtime.requestCount()
        XCTAssertEqual(count, 1)
        if let close = otherWindow.finishNativeClose() { _ = await close.value }
        if let close = workspace.finishNativeClose() { _ = await close.value }
    }

    func testBackgroundingReplyPreservesOtherChatComposerPreferences() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let first = try await library.createThread(), second = try await library.createThread()
        let gate = WorkspaceAsyncGate()
        await gate.release()
        let runtime = WorkspaceGatedRuntime(cancellationGate: gate)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.selectChat(threadID: second.id)
        let source = try XCTUnwrap(workspace.chatStore(for: paneID)), vaultID = UUID()
        source.setMemoryToolsEnabled(true)
        source.setMemoryDestination("notes")
        source.setMemoryWorkspace("fixture", vaultID: vaultID)
        workspace.selectChat(threadID: first.id)
        source.draft = "Plain text question"
        XCTAssertTrue(source.send())
        let request = try await runtime.nextRequest()
        workspace.selectChat(threadID: second.id)
        let replacement = try XCTUnwrap(workspace.chatStore(for: paneID))
        XCTAssertTrue(replacement.memoryToolsEnabled)
        XCTAssertEqual(replacement.memoryDestination, "notes")
        XCTAssertEqual(replacement.memoryWorkspace(vaultID: vaultID), "fixture")
        await runtime.emit(.completed(text: "Done", finishReason: "stop", usage: nil), requestID: request.requestID)
        try await eventually { !source.isRunning }
        if let close = workspace.finishNativeClose() { _ = await close.value }
    }

    func testRoutedTextRepliesRejoinForLocalAPICodexAndClaude() async throws {
        for kind in [NativeLocalProviderKind.ollama, .openai, .codex, .claude] {
            let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
            let library = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatThreadMemoryStorage())
            await library.load()
            let thread = try await library.createThread()
            let gate = WorkspaceAsyncGate()
            await gate.release()
            let engine = WorkspaceGatedRuntime(cancellationGate: gate)
            let subscription = WorkspaceSubscriptionFixtureRuntime(engine: engine)
            let admissionID = UUID().uuidString
            let router = NativeProviderRoutingRuntime(local: engine, preparedSubscriptions: [.codex, .claude],
                resolve: { routedKind, ticket in
                    XCTAssertEqual(routedKind, kind)
                    XCTAssertEqual(ticket, admissionID)
                    return subscription
                })
            let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue,
                modelId: kind == .claude ? "default" : "fixture-model", baseUrl: kind.publicAPIEndpoint ?? (kind.isSubscription ? "" : "http://127.0.0.1:1"))
            let source = NativeChatPaneStore(paneID: UUID(), runtime: router, provider: provider,
                configuration: { .init(provider: provider,
                    subscriptionConnectionID: kind.isSubscription ? admissionID : nil) },
                library: library, requiresDurableLibrary: true)
            source.select(threadID: thread.id)
            source.draft = "Synthetic route fixture"
            XCTAssertTrue(source.send(), "\(kind): \(source.errorMessage ?? "no error")")
            let request = try await engine.nextRequest()
            XCTAssertEqual(request.provider.kind, kind)
            await engine.emit(.delta("One "), requestID: request.requestID)
            try await eventually { source.streamingResponse == "One " }
            await source.closePresentation().value
            let rejoined = NativeChatPaneStore(paneID: UUID(), runtime: WorkspaceRuntimeStub(),
                provider: provider, library: library, requiresDurableLibrary: true)
            rejoined.select(threadID: thread.id)
            XCTAssertEqual(rejoined.streamingResponse, "One ")
            await engine.emit(.delta("two"), requestID: request.requestID)
            try await eventually { rejoined.streamingResponse == "One two" }
            await engine.emit(.completed(text: "One two", finishReason: "stop", usage: nil), requestID: request.requestID)
            try await eventually { !rejoined.isRunning }
            XCTAssertEqual(rejoined.messages.filter { $0.role == .assistant }.map(\.content), ["One two"])
            XCTAssertEqual(rejoined.streamingResponse, "")
            let count = await engine.requestCount()
            XCTAssertEqual(count, 1)
            await rejoined.retire().value
        }
    }

    func testPaneCloseRetainsDrainOwnershipUntilCrossWindowDeleteCompletes() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let gate = WorkspaceAsyncGate(), runtime = WorkspaceGatedRuntime(cancellationGate: gate)
        let factory = WorkspaceRuntimeFactory(first: runtime)
        let workspace = WorkspaceStore(makeChatRuntime: { factory.make() })
        workspace.bindChatLibrary(library)
        let firstPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        let thread = try await library.createThread()
        workspace.selectChat(threadID: thread.id)
        workspace.add(.chat)
        let first = try XCTUnwrap(workspace.chatStore(for: firstPaneID))
        first.draft = "Close while running"
        XCTAssertTrue(first.send())
        _ = try await runtime.nextRequest()

        workspace.requestClose(firstPaneID)
        XCTAssertNil(workspace.chatStore(for: firstPaneID))
        XCTAssertTrue(first.isRunning)
        let confirmation = try XCTUnwrap(library.makeDeleteConfirmation(threadID: thread.id))
        let deleting = Task {
            try await library.delete(confirmation, runtimeCleanupWait: .seconds(2))
        }
        await gate.waitUntilEntered()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNotNil(library.thread(id: thread.id), "Delete bypassed a closed pane's cancellation drain")

        await gate.release()
        try await deleting.value
        XCTAssertNil(library.thread(id: thread.id))
    }

    func testGracefulQuitReloadsPartialAsInterruptedButPreservesPriorManualStop() async throws {
        for manuallyStopped in [false, true] {
            let root = try disposablePath("fusion-quit-rejoin")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: root) }
            let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
            let partial = "Saved e\u{301} reply"
            let threadID = try await finishGracefulQuitFixture(root: root, owner: owner, profile: profile,
                partial: partial, manuallyStopped: manuallyStopped)
            // The first fixture frame has returned, releasing its actual folder-session lock.
            let reloaded = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
            await reloaded.load()
            XCTAssertEqual(reloaded.state, .ready)
            try await reloaded.hydrateFolderThread(threadID)
            let expected: NativeChatExecutionStatus = manuallyStopped ? .cancelled : .interrupted
            XCTAssertEqual(reloaded.thread(id: threadID)?.executions.last?.status, expected)
            XCTAssertEqual(reloaded.thread(id: threadID)?.responseStates.last?.content, partial)
            let restored = NativeChatPaneStore(paneID: UUID(), runtime: WorkspaceRuntimeStub(),
                provider: .developerDefault, library: reloaded)
            restored.select(threadID: threadID)
            restored.draft = "Unsent hydration probe"
            try await eventually { restored.canSend }
            restored.draft = ""
            XCTAssertEqual(restored.canContinueInterruptedResponse, !manuallyStopped)
            await restored.retire().value
        }
    }

    private func finishGracefulQuitFixture(root: URL, owner: LocalProfileID, profile: WorkspaceChatProfile,
                                          partial: String, manuallyStopped: Bool) async throws -> UUID {
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)
        let thread = try await library.createThread()
        let gate = WorkspaceAsyncGate()
        await gate.release()
        let runtime = WorkspaceGatedRuntime(cancellationGate: gate)
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.bindChatLibrary(library)
        let chat = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        chat.draft = "Quit fixture"
        try await eventually { chat.canSend }
        XCTAssertTrue(chat.send())
        let request = try await runtime.nextRequest()
        await runtime.emit(.delta(partial), requestID: request.requestID)
        try await eventually { chat.streamingResponse == partial }
        if manuallyStopped { chat.cancel() }
        let quit = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        try await eventually { await quit.drain() }
        XCTAssertEqual(library.thread(id: thread.id)?.executions.last?.status,
            manuallyStopped ? .cancelled : .interrupted)
        if let close = workspace.finishNativeClose() { _ = await close.value }
        return thread.id
    }

    func testQuitAfterPaneCloseStillJoinsTheClosedPanesCancellation() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let library = NativeChatLibraryService(
            ownerID: owner, profile: profile, storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let gate = WorkspaceAsyncGate(), runtime = WorkspaceGatedRuntime(cancellationGate: gate)
        let factory = WorkspaceRuntimeFactory(first: runtime)
        let workspace = WorkspaceStore(makeChatRuntime: { factory.make() })
        workspace.bindChatLibrary(library)
        let firstPaneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        let thread = try await library.createThread()
        workspace.selectChat(threadID: thread.id)
        workspace.add(.chat)
        let first = try XCTUnwrap(workspace.chatStore(for: firstPaneID))
        first.draft = "Close before quit"
        XCTAssertTrue(first.send())
        _ = try await runtime.nextRequest()

        workspace.requestClose(firstPaneID)
        XCTAssertTrue(first.isRunning)
        let preparation = try XCTUnwrap(library.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        await gate.waitUntilEntered()
        let didDrain = await preparation.drain()
        XCTAssertFalse(didDrain, "Quit accepted while retained cancellation cleanup was pending")
        preparation.cancel()
        await gate.release()
        try await eventually { library.state == .ready }
    }

    func testWindowCloseInvalidatesAndJoinsHeldBranchWithoutLateSelectionOrProviderLaunch() async throws {
        let owner = LocalProfileID(), profile = WorkspaceChatProfile(owner)
        let storage = WorkspaceHeldBranchStorage()
        let library = NativeChatLibraryService(ownerID: owner, profile: profile, storage: storage)
        await library.load()
        let created = try await library.createThread()
        let seedGate = WorkspaceAsyncGate(), seedRuntime = WorkspaceGatedRuntime(cancellationGate: seedGate)
        let seedPane = NativeChatPaneStore(
            paneID: UUID(), runtime: seedRuntime, provider: .developerDefault, library: library
        )
        seedPane.select(threadID: created.id)
        seedPane.draft = "Close during branch"
        XCTAssertTrue(seedPane.send())
        _ = try await seedRuntime.nextRequest()
        seedPane.cancel()
        await seedGate.waitUntilEntered()
        await seedGate.release()
        await seedPane.drain().value
        try await eventually { await library.drain(threadID: created.id) }
        let source = try XCTUnwrap(library.thread(id: created.id))

        let runtime = WorkspaceGatedRuntime(cancellationGate: WorkspaceAsyncGate())
        let factory = WorkspaceRuntimeFactory(first: runtime)
        let workspace = WorkspaceStore(makeChatRuntime: { factory.make() })
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        workspace.selectChat(threadID: source.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        await storage.holdNextBranch()
        XCTAssertTrue(pane.confirmBranch(try XCTUnwrap(pane.makeRetryConfirmation())))
        try await eventually { await storage.isHeld() }

        let close = try XCTUnwrap(workspace.finishNativeClose())
        XCTAssertEqual(pane.state, .closed)
        var finished = false
        let waiting = Task {
            _ = await close.value
            finished = true
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(finished, "Window close returned before the branch storage transaction drained")

        await storage.release()
        await waiting.value
        XCTAssertTrue(workspace.isClosed)
        let requestCount = await runtime.requestCount()
        XCTAssertEqual(requestCount, 0)
        XCTAssertTrue(library.threads.contains { $0.lineage?.parentThreadID == source.id })
    }

    private func eventually(
        timeout: Duration = .seconds(2),
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: timeout)
        while !(await condition()) {
            guard clock.now < deadline else { throw NativeChatWorkspaceTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum NativeChatWorkspaceTestError: Error { case timedOut }

private actor WorkspaceChatProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private actor WorkspaceRuntimeStub: LegacyPreparedTestRuntime {
    nonisolated func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in continuation.finish() }
    }

    func cancel(requestID: String) {}
}

private actor WorkspaceFailingAppendStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var shouldFailAppend = false

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        if shouldFailAppend, mutation.kind == .beginExecution {
            shouldFailAppend = false
            throw NativeChatLibraryError.documentTooLarge
        }
        return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }

    func failNextAppend() { shouldFailAppend = true }
}

private actor WorkspaceHeldBranchStorage: NativeChatThreadStoring {
    private let base = NativeChatThreadMemoryStorage()
    private var shouldHold = false
    private var entered = false
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func load(ownerID: LocalProfileID) async throws -> NativeChatLibraryDocument {
        try await base.load(ownerID: ownerID)
    }

    func mutate(ownerID: LocalProfileID, mutationID: NativeChatMutationID,
                mutation: NativeChatStorageMutation) async throws -> NativeChatStorageMutationResult {
        if shouldHold, mutation.kind == .branchThread {
            entered = true
            if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
            shouldHold = false
        }
        return try await base.mutate(ownerID: ownerID, mutationID: mutationID, mutation: mutation)
    }

    func holdNextBranch() { shouldHold = true; entered = false; released = false }
    func isHeld() -> Bool { entered }
    func release() {
        released = true
        let waiting = releaseWaiters; releaseWaiters.removeAll(); waiting.forEach { $0.resume() }
    }
}

@MainActor
private final class WorkspaceRuntimeFactory {
    private var runtimes: [any NativeChatRuntime]
    init(first: any NativeChatRuntime) { runtimes = [first] }
    init(_ runtimes: [any NativeChatRuntime]) { self.runtimes = runtimes }
    func make() -> any NativeChatRuntime {
        if !runtimes.isEmpty { return runtimes.removeFirst() }
        return WorkspaceRuntimeStub()
    }
}

private struct WorkspaceSubscriptionFixtureRuntime: NativeChatRuntime {
    let engine: WorkspaceGatedRuntime
    func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool { true }
    func prepareRun(for request: NativeRuntimeGenerateRequest, toolHandler: NativeWorkspaceToolHandler?,
                    subscriptionBinding: NativeSubscriptionRunBinding?, workspaceBinding: NativeWorkspaceRunBinding?) throws -> NativePreparedRuntimeRun {
        XCTAssertNil(toolHandler)
        XCTAssertNil(subscriptionBinding)
        XCTAssertNil(workspaceBinding)
        return NativePreparedRuntimeRun(requestID: request.requestID,
            start: { engine.events(for: request) },
            cancel: { Task { await engine.cancel(requestID: request.requestID) } },
            cleanup: { _ in .settled }, acknowledge: { true })
    }
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        engine.events(for: request)
    }
    func cancel(requestID: String) async { await engine.cancel(requestID: requestID) }
}

private actor WorkspaceGatedRuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    private let cancellationGate: WorkspaceAsyncGate

    init(cancellationGate: WorkspaceAsyncGate) { self.cancellationGate = cancellationGate }

    nonisolated func events(
        for request: NativeRuntimeGenerateRequest
    ) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.register(request, continuation: continuation) }
        }
    }

    func cancel(requestID: String) async {
        await cancellationGate.enter()
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
    }

    func nextRequest() async throws -> NativeRuntimeGenerateRequest {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(2))
        while requests.isEmpty {
            guard clock.now < deadline else { throw NativeChatWorkspaceTestError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        return requests[0]
    }

    func requestCount() -> Int { requests.count }

    func emit(_ event: NativeRuntimeEvent, requestID: String) {
        streams[requestID]?.yield(event)
        if case .completed = event { streams.removeValue(forKey: requestID)?.finish() }
    }

    private func register(
        _ request: NativeRuntimeGenerateRequest,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation
    ) {
        requests.append(request)
        streams[request.requestID] = continuation
    }
}

private actor WorkspaceAsyncGate {
    private var entered = false, released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        entered = true
        let waiters = entryWaiters; entryWaiters.removeAll(); waiters.forEach { $0.resume() }
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters; releaseWaiters.removeAll(); waiters.forEach { $0.resume() }
    }
}
