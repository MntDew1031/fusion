import AppKit
import Darwin
import Foundation
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeChatFolderServiceTests: XCTestCase {
    func testRenameCannotTrapBulkSelectionOrBlockAnotherChat() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let first = try await library.createThread()
        let second = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: first.id)

        workspace.beginChatSelection()
        XCTAssertTrue(workspace.isSelectingChats)
        workspace.requestChatRename(threadID: first.id)
        XCTAssertNil(workspace.pendingChatRename, "Bulk selection must not acquire an invisible editor")
        workspace.endChatSelection()

        workspace.requestChatRename(threadID: first.id)
        XCTAssertEqual(workspace.pendingChatRename?.threadID, first.id)
        XCTAssertTrue(workspace.canCreateChat, "Inline Rename cannot reserve the workspace")
        workspace.selectChat(threadID: second.id)
        XCTAssertNil(workspace.pendingChatRename, "Choosing another chat ends inline Rename")
        XCTAssertEqual(workspace.focusedChatThreadID, second.id)
    }

    func testRenameOfSearchResultKeepsItsActiveAndArchivedQueryOnCancel() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.bindChatLibrary(library)
        for archived in [false, true] {
            if archived {
                workspace.setChatListFlag(.archived, value: true, threadID: thread.id)
                try await eventually { library.archivedChatIDs.contains(thread.id) &&
                    library.canChangeListFlags(threadID: thread.id) }
            }
            workspace.showsArchivedChats = archived
            workspace.chatSearchQuery = thread.title
            XCTAssertEqual(workspace.recentChats.map(\.id), [thread.id])
            workspace.requestChatRename(threadID: thread.id)
            XCTAssertEqual(workspace.chatSearchQuery, thread.title)
            workspace.cancelChatRename()
            XCTAssertEqual(workspace.chatSearchQuery, thread.title)
            XCTAssertEqual(workspace.recentChats.map(\.id), [thread.id])
        }
    }

    func testFailedArchiveUndoRetainsOnlyTheSameExactRetry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.bindChatLibrary(library)
        workspace.setChatListFlag(.archived, value: true, threadID: thread.id)
        try await eventually { workspace.canUndoRecentlyArchivedChat }
        let undoID = try XCTUnwrap(workspace.recentChatArchive?.id)

        let metadata = try XCTUnwrap(FileManager.default.enumerator(at: fixture.root,
            includingPropertiesForKeys: nil)?.allObjects.compactMap { $0 as? URL }
            .first(where: { $0.lastPathComponent == "meta.json" }))
        let held = metadata.deletingLastPathComponent().appendingPathComponent("meta.json.held")
        try FileManager.default.moveItem(at: metadata, to: held)
        defer {
            if FileManager.default.fileExists(atPath: held.path) {
                try? FileManager.default.moveItem(at: held, to: metadata)
            }
        }
        workspace.undoRecentlyArchivedChat(undoID)
        try await eventually { workspace.errorMessage != nil }
        try FileManager.default.moveItem(at: held, to: metadata)
        XCTAssertTrue(library.archivedChatIDs.contains(thread.id))
        XCTAssertEqual(workspace.recentChatArchive?.id, undoID)
        XCTAssertTrue(workspace.canUndoRecentlyArchivedChat)
        workspace.undoRecentlyArchivedChat(undoID)
        try await eventually { !library.archivedChatIDs.contains(thread.id) }
        XCTAssertNil(workspace.recentChatArchive)
        XCTAssertNil(workspace.errorMessage, "A successful retry clears the previous chat action warning")
    }

    func testFailedChatActionNoticeClearsWhenOpeningAnotherChat() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let first = try await library.createThread()
        let second = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: first.id)
        workspace.setChatListFlag(.archived, value: true, threadID: first.id)
        try await eventually { workspace.canUndoRecentlyArchivedChat }
        let undoID = try XCTUnwrap(workspace.recentChatArchive?.id)

        let files = FileManager.default.enumerator(at: fixture.root, includingPropertiesForKeys: nil)
        let metadata = try XCTUnwrap(files?.allObjects.compactMap { $0 as? URL }.first {
            $0.lastPathComponent == "meta.json" &&
                $0.deletingLastPathComponent().lastPathComponent.lowercased() == first.id.uuidString.lowercased()
        })
        let held = metadata.deletingLastPathComponent().appendingPathComponent("meta.json.held")
        try FileManager.default.moveItem(at: metadata, to: held)
        defer { try? FileManager.default.moveItem(at: held, to: metadata) }
        workspace.undoRecentlyArchivedChat(undoID)
        try await eventually { workspace.errorMessage != nil }

        workspace.selectChat(threadID: second.id)
        XCTAssertEqual(workspace.focusedChatThreadID, second.id)
        XCTAssertNil(workspace.errorMessage)
    }

    func testArchivedChatRestoresToActiveListWithItsSelectionAndKeptDraft() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        pane.draft = "Retained draft"

        workspace.setChatListFlag(.archived, value: true, threadID: thread.id)
        try await eventually {
            library.archivedChatIDs.contains(thread.id) && library.canChangeListFlags(threadID: thread.id)
        }
        workspace.showsArchivedChats = true
        XCTAssertEqual(workspace.recentChats.map(\.id), [thread.id])
        workspace.setChatListFlag(.archived, value: false, threadID: thread.id)
        try await eventually {
            !library.archivedChatIDs.contains(thread.id) && library.canChangeListFlags(threadID: thread.id)
        }
        XCTAssertFalse(workspace.showsArchivedChats)
        XCTAssertEqual(workspace.focusedChatThreadID, thread.id)
        XCTAssertEqual(workspace.recentChats.map(\.id), [thread.id])
        XCTAssertEqual(pane.draft, "Retained draft")
    }

    func testArchiveUndoRestoresOnlyItsExactSavedChat() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let first = try await library.createThread()
        let second = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: first.id)

        workspace.setChatListFlag(.archived, value: true, threadID: first.id)
        try await eventually { workspace.recentChatArchive?.threadID == first.id }
        let undoID = try XCTUnwrap(workspace.recentChatArchive?.id)
        workspace.undoRecentlyArchivedChat(UUID())
        XCTAssertTrue(library.archivedChatIDs.contains(first.id))
        workspace.undoRecentlyArchivedChat(undoID)
        try await eventually { !library.archivedChatIDs.contains(first.id) && workspace.recentChatArchive == nil }
        XCTAssertNil(workspace.recentChatArchive)
        XCTAssertFalse(library.archivedChatIDs.contains(second.id))
        XCTAssertEqual(workspace.focusedChatThreadID, first.id)
    }

    func testArchiveUndoExpiresWhenTheArchivedThreadChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.bindChatLibrary(library)
        workspace.setChatListFlag(.archived, value: true, threadID: thread.id)
        try await eventually { workspace.recentChatArchive?.threadID == thread.id }
        let undoID = try XCTUnwrap(workspace.recentChatArchive?.id)
        let archived = try XCTUnwrap(library.thread(id: thread.id))
        _ = try await library.rename(threadID: thread.id, expectedRevision: archived.revision, title: "Changed while archived")
        XCTAssertFalse(workspace.canUndoRecentlyArchivedChat)
        workspace.undoRecentlyArchivedChat(undoID)
        XCTAssertTrue(library.archivedChatIDs.contains(thread.id))
    }

    func testInlineRenameCancelKeepsTitleAndReturnUsesTheCapturedRevision() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let thread = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.bindChatLibrary(library)

        workspace.requestChatRename(threadID: thread.id)
        let canceled = try XCTUnwrap(workspace.pendingChatRename)
        workspace.chatRenameDraft = "Canceled title"
        workspace.cancelChatRename(canceled.id)
        XCTAssertEqual(library.thread(id: thread.id)?.title, thread.title)
        XCTAssertNil(workspace.pendingChatRename)

        workspace.requestChatRename(threadID: thread.id)
        let saved = try XCTUnwrap(workspace.pendingChatRename)
        workspace.chatRenameDraft = "Saved inline title"
        workspace.confirmChatRename(saved.id)
        try await eventually { library.thread(id: thread.id)?.title == "Saved inline title" }
        XCTAssertNil(workspace.pendingChatRename)
    }

    func testExternalRenameRevealsItsExactActiveOrArchivedChatAcrossSearch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let active = try await library.createThread()
        let archived = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.bindChatLibrary(library)

        workspace.showsArchivedChats = true
        workspace.chatSearchQuery = "unmatched filter"
        workspace.requestChatRename(threadID: active.id)
        XCTAssertEqual(workspace.pendingChatRename?.threadID, active.id)
        let oldIntentID = try XCTUnwrap(workspace.pendingChatRename?.id)
        XCTAssertFalse(workspace.showsArchivedChats)
        XCTAssertEqual(workspace.chatSearchQuery, "")
        workspace.cancelChatRename()

        workspace.setChatListFlag(.archived, value: true, threadID: archived.id)
        try await eventually {
            library.archivedChatIDs.contains(archived.id) && library.canChangeListFlags(threadID: archived.id)
        }
        workspace.showsArchivedChats = false
        workspace.chatSearchQuery = "unmatched filter"
        workspace.requestChatRename(threadID: archived.id)
        workspace.cancelChatRename(oldIntentID)
        XCTAssertEqual(workspace.pendingChatRename?.threadID, archived.id)
        XCTAssertTrue(workspace.showsArchivedChats)
        XCTAssertEqual(workspace.chatSearchQuery, "")
        XCTAssertEqual(workspace.recentChats.map(\.id), [archived.id])
    }

    func test77A4NotificationTapSelectsExactChat() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let first = try await library.createThread()
        let target = try await library.createThread()
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: first.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        XCTAssertEqual(pane.selectedThreadID, first.id)

        let window = NotificationRouteWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let router = NativeSettingsWorkspaceRouter(activateForNotification: {})
        router.register(window: window, workspace: workspace)
        defer { router.unregister(workspace: workspace) }
        router.openNotificationChat(ownerID: LocalProfileID(), threadID: target.id, currentOwnerID: fixture.owner)
        XCTAssertEqual(pane.selectedThreadID, first.id)
        XCTAssertEqual(window.frontRequests, 0)
        router.openNotificationChat(ownerID: fixture.owner, threadID: target.id, currentOwnerID: fixture.owner)
        try await eventually { pane.selectedThreadID == target.id }
        XCTAssertEqual(window.frontRequests, 1)
    }

    func testDismissedBranchNoticeSurvivesFreshStoreWithoutHidingSiblingOrChangingAnActiveBranch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let suite = "fusion-74p-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = try await seed(store: NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner),
            owner: fixture.owner, count: 2)
        let firstID: UUID, secondID: UUID
        do {
            let preferences = NativeChatApprovalPreferences(defaults: defaults)
            let service = fixture.service(profile: FolderProfile(fixture.owner))
            await service.load()
            try await service.hydrateFolderThread(source.id)
            let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() },
                chatApprovalPreferences: preferences)
            workspace.nativeCompositionIsClear = { true }
            workspace.bindChatLibrary(service)
            workspace.selectChat(threadID: source.id)
            let paneID = workspace.layout.focusedPaneID
            let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
            let sourceThread = try XCTUnwrap(service.thread(id: source.id))
            let targetID = try XCTUnwrap(sourceThread.messages.last?.id)

            workspace.branchFromMessage(paneID: paneID, threadID: source.id,
                selectionGeneration: pane.selectionGeneration, messageID: targetID)
            try await eventually { service.threads.count == 2 && pane.selectedThreadID != source.id }
            firstID = try XCTUnwrap(pane.selectedThreadID)
            workspace.selectChat(threadID: source.id)
            try await eventually { pane.selectedThreadID == source.id }
            workspace.branchFromMessage(paneID: paneID, threadID: source.id,
                selectionGeneration: pane.selectionGeneration, messageID: targetID)
            try await eventually { service.threads.count == 3 && pane.selectedThreadID != source.id }
            secondID = try XCTUnwrap(pane.selectedThreadID)
            XCTAssertNotEqual(firstID, secondID)

            let firstKey = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: firstID)
            let secondKey = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: secondID)
            XCTAssertFalse(preferences.isBranchNoticeDismissed(for: firstKey))
            XCTAssertFalse(preferences.isBranchNoticeDismissed(for: secondKey))
            let firstThread = try XCTUnwrap(service.thread(id: firstID))
            let run = NativeChatRunOwner(paneID: paneID, threadID: firstID,
                selectionGeneration: pane.selectionGeneration, requestID: "branch-notice-test")
            try service.reserveRun(run)
            XCTAssertFalse(service.canChangeListFlags(threadID: firstID))
            XCTAssertTrue(preferences.dismissBranchNotice(for: firstKey))
            XCTAssertEqual(service.thread(id: firstID), firstThread,
                "Closing a presentation notice must not revise or interrupt a responding chat")
            service.releaseRun(run)
            XCTAssertTrue(preferences.isBranchNoticeDismissed(for: firstKey))
            XCTAssertFalse(preferences.isBranchNoticeDismissed(for: secondKey))
        }

        let reopened = fixture.service(profile: FolderProfile(fixture.owner))
        await reopened.load()
        XCTAssertTrue(reopened.isReady, "The first store must release its session before a fresh load")
        let firstKey = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: firstID)
        let secondKey = NativeChatModelSelectionKey(ownerID: fixture.owner, threadID: secondID)
        let reopenedPreferences = NativeChatApprovalPreferences(
            defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertTrue(reopenedPreferences.isBranchNoticeDismissed(for: firstKey))
        XCTAssertFalse(reopenedPreferences.isBranchNoticeDismissed(for: secondKey))
        let reopenedSource = try XCTUnwrap(reopened.thread(id: source.id))
        for branchID in [firstID, secondID] {
            let branch = try XCTUnwrap(reopened.thread(id: branchID))
            XCTAssertEqual(branch.lineage?.parentThreadID, source.id)
            XCTAssertEqual(ChatLineagePresentation(thread: branch, parent: reopenedSource)?.text,
                "Branched from \(reopenedSource.title)")
        }
    }

    func testPinAndArchiveSurviveReopenAndArchivedSearchRespectsScope() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let profile = FolderProfile(fixture.owner)
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let seeded = try await seed(store: store, owner: fixture.owner, count: 100)
        do {
            let service = fixture.service(profile: profile)
            await service.load()
            let revision = try XCTUnwrap(service.thread(id: seeded.id)).revision
            try await service.setListFlag(threadID: seeded.id, revision: revision, flag: .pinned, value: true)
            XCTAssertTrue(service.pinnedChatIDs.contains(seeded.id))
            do {
                try await service.setListFlag(threadID: seeded.id, revision: revision, flag: .archived, value: true)
                XCTFail("A stale chat row changed the archive flag")
            } catch NativeChatLibraryServiceError.staleSelection { }
            let current = try XCTUnwrap(service.thread(id: seeded.id))
            try await service.setListFlag(threadID: seeded.id, revision: current.revision, flag: .archived, value: true)
            XCTAssertEqual(service.archivedChatIDs, [seeded.id])
        }

        let reopened = fixture.service(profile: profile)
        await reopened.load()
        XCTAssertEqual(reopened.pinnedChatIDs, [seeded.id])
        XCTAssertEqual(reopened.archivedChatIDs, [seeded.id])
        XCTAssertTrue(reopened.hasEarlierArchivedHistory(threadID: seeded.id))
        let found = try await reopened.archivedHistoryContains(threadID: seeded.id, query: seeded.oldest)
        XCTAssertTrue(found)
        try await reopened.hydrateFolderThread(seeded.id)
        let workspace = WorkspaceStore()
        workspace.bindChatLibrary(reopened)
        XCTAssertTrue(workspace.recentChats.isEmpty)
        workspace.showsArchivedChats = true
        XCTAssertEqual(workspace.recentChats.map(\.id), [seeded.id])
        workspace.selectChat(threadID: seeded.id)
        let pane = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        pane.draft = "Keep the archived chat unchanged"
        XCTAssertFalse(pane.canSend)
        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.errorMessage, "Restore this chat to send new messages.")
        workspace.chatSearchQuery = seeded.oldest
        let searchKey = try XCTUnwrap(workspace.archivedChatSearchKey)
        await workspace.searchArchivedChats(key: searchKey)
        XCTAssertEqual(workspace.archivedChatSearchKey, searchKey)
        XCTAssertNil(workspace.archivedChatSearchIssue)
        XCTAssertEqual(workspace.recentChats.map(\.id), [seeded.id])
        workspace.beginChatSelection()
        workspace.toggleChatSelection(threadID: seeded.id)
        XCTAssertTrue(workspace.canRequestBulkChatDelete)
        workspace.showsArchivedChats = false
        XCTAssertFalse(workspace.canRequestBulkChatDelete)
        XCTAssertEqual(workspace.selectedChatCount, 0)
        workspace.showsArchivedChats = true
        let archived = try XCTUnwrap(reopened.thread(id: seeded.id))
        try await reopened.setListFlag(threadID: seeded.id, revision: archived.revision, flag: .archived, value: false)
        XCTAssertTrue(workspace.recentChats.isEmpty)
        workspace.showsArchivedChats = false
        workspace.chatSearchQuery = ""
        XCTAssertEqual(workspace.recentChats.map(\.id), [seeded.id])
        let restored = try XCTUnwrap(reopened.thread(id: seeded.id))
        try await reopened.setListFlag(threadID: seeded.id, revision: restored.revision, flag: .pinned, value: false)
        XCTAssertTrue(reopened.pinnedChatIDs.isEmpty)
        let head = try await store.metadata(threadID: seeded.id)
        XCTAssertFalse(head.pinned)
        XCTAssertFalse(head.archived)
        XCTAssertEqual(head.messageCount, 100)
    }

    func testFocusedListCommandsAndBranchFromMessageDoNotDispatch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let storage = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let seeded = try await seed(store: storage, owner: fixture.owner, count: 100)
        let service = fixture.service(profile: FolderProfile(fixture.owner))
        await service.load()
        try await service.hydrateFolderThread(seeded.id)
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(service)
        workspace.selectChat(threadID: seeded.id)
        try await eventually { workspace.focusedChatThreadID == seeded.id && workspace.canChangeFocusedChatListFlags }

        workspace.toggleFocusedChatListFlag(.pinned)
        try await eventually { workspace.focusedChatIsPinned && workspace.canChangeFocusedChatListFlags }
        workspace.toggleFocusedChatListFlag(.archived)
        try await eventually { workspace.focusedChatIsArchived && workspace.canChangeFocusedChatListFlags }
        XCTAssertTrue(workspace.recentChats.isEmpty)
        workspace.toggleArchivedChats()
        XCTAssertEqual(workspace.recentChats.map(\.id), [seeded.id])
        workspace.toggleFocusedChatListFlag(.archived)
        try await eventually { !workspace.focusedChatIsArchived && workspace.canChangeFocusedChatListFlags }
        workspace.toggleArchivedChats()
        workspace.toggleFocusedChatListFlag(.pinned)
        try await eventually { !workspace.focusedChatIsPinned && workspace.canChangeFocusedChatListFlags }

        let paneID = workspace.layout.focusedPaneID
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        let source = try XCTUnwrap(service.thread(id: seeded.id))
        let target = try XCTUnwrap(source.messages.first(where: { $0.role == .assistant }))
        let selection = pane.selectionGeneration
        workspace.branchFromMessage(paneID: paneID, threadID: source.id, selectionGeneration: selection, messageID: target.id)
        try await eventually { service.threads.count == 2 && workspace.focusedChatThreadID != source.id }
        let branch = try XCTUnwrap(service.threads.first { $0.id != source.id })
        XCTAssertEqual(workspace.focusedChatThreadID, branch.id)
        XCTAssertEqual(branch.title, source.title + " (branch)")
        let savedBranch = try await storage.metadata(threadID: branch.id)
        XCTAssertEqual(savedBranch.title, branch.title)
        XCTAssertEqual(pane.draft, "")
        XCTAssertTrue(pane.composerAttachments.isEmpty)
        XCTAssertEqual(branch.lineage?.parentMessageID, target.id)
        XCTAssertEqual(branch.messages.last, target)
        XCTAssertTrue(branch.executions.isEmpty)
        XCTAssertEqual(service.thread(id: source.id), source)
        workspace.branchFromMessage(paneID: paneID, threadID: source.id, selectionGeneration: selection, messageID: target.id)
        XCTAssertEqual(service.threads.count, 2, "An old pane selection cannot create another branch")
    }

    func testLocalAndAPISideChatSendAndCloseLeaveWholeProfileUnchanged() async throws {
        for kind in NativeLocalProviderKind.localCases {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
            let seeded = try await seed(store: store, owner: fixture.owner, count: 8)
            let snapshot = try await store.metadata(threadID: seeded.id)
            let covered = try await store.captureContext(threadID: seeded.id, expectedRevision: snapshot.revision,
                maximumMessages: 2, maximumUTF8Bytes: 8_192)
            let summary = try await store.commitContext(capture: covered, summary: "Fixture side-chat summary",
                createdAtMilliseconds: 20_000)
            let expected = try await store.captureContext(threadID: seeded.id, expectedRevision: snapshot.revision,
                maximumMessages: 60, maximumUTF8Bytes: 65_536)
            let library = fixture.service(profile: FolderProfile(fixture.owner))
            await library.load()
            let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue,
                modelId: "fixture-side-chat", baseUrl: kind.publicAPIEndpoint ?? "http://127.0.0.1:1/v1")
            let runtime = AutomaticMemoryRuntime { _ in
                AutomaticMemoryRunProbe(events: [.completed(text: "Fixture ephemeral answer", finishReason: "stop", usage: nil)])
            }
            let persistence = WorkspacePresentationFileStorage(rootURL: fixture.root)
            let presentation = WorkspacePresentationCoordinator(ownerID: fixture.owner, storage: persistence)
            await presentation.load()
            let session = presentation.claim(sceneID: nil)
            let fixtureCredential: String? = kind == .anthropic ? "synthetic-side-chat-key" : nil
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                chatConfiguration: { .init(provider: provider, apiKey: fixtureCredential) },
                presentationSession: session)
            workspace.nativeCompositionIsClear = { true }
            workspace.bindChatLibrary(library)
            workspace.selectChat(threadID: seeded.id)
            let parentPaneID = workspace.layout.focusedPaneID
            try await eventually { workspace.canOpenSideChat(from: parentPaneID) }
            let flushed = await session.flush()
            XCTAssertTrue(flushed)
            let before = try profileTree(fixture.root)
            let layout = workspace.layout
            let opening = try XCTUnwrap(workspace.openSideChat(from: parentPaneID))
            await opening.value
            let side = try XCTUnwrap(workspace.sideChat)
            XCTAssertEqual(try profileTree(fixture.root), before, "\(kind) changed the profile while opening")
            XCTAssertTrue(side.pane.messages.isEmpty)
            side.pane.draft = "Fixture ephemeral prompt"
            XCTAssertTrue(side.pane.send())
            try await eventually { side.pane.sideChatCanKeep }
            let prepared = try XCTUnwrap(runtime.preparations.first)
            XCTAssertEqual(runtime.preparations.count, 1)
            XCTAssertEqual(prepared.request.provider, provider)
            XCTAssertEqual(prepared.request.prompt, "Fixture ephemeral prompt")
            XCTAssertEqual(prepared.request.history, [NativeChatContextAssembly.message(for: summary)] +
                expected.messages.map { .init(role: $0.role == .user ? .user : .assistant, content: $0.content) })
            XCTAssertFalse(prepared.hadToolHandler || prepared.hadWorkspaceBinding || prepared.hadSubscriptionBinding)
            XCTAssertNil(prepared.request.browserBinding)
            XCTAssertNil(prepared.request.memoryBinding)
            XCTAssertEqual(side.pane.messages.map(\.content), ["Fixture ephemeral prompt", "Fixture ephemeral answer"])
            let closing = try XCTUnwrap(workspace.closeSideChat())
            await closing.value
            XCTAssertNil(workspace.sideChat)
            XCTAssertEqual(workspace.layout, layout)
            XCTAssertEqual(workspace.focusedChatThreadID, seeded.id)
            XCTAssertEqual(library.threads.count, 1)
            let settled = await session.flush()
            XCTAssertTrue(settled)
            XCTAssertEqual(try profileTree(fixture.root), before, "\(kind) changed paths, sizes, mtimes or inodes")
            session.release()
        }
    }

    func test73NSideChatLeavesHistoryButNoTranscript() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let ledger = NativeAgentRunHistoryLedger(rootURL: fixture.root, ownerID: fixture.owner)
        try await ledger.load()
        library.agentRunHistory = ledger
        let receipt = try await performSyntheticSideChat(library, root: fixture.root)
        XCTAssertTrue(receipt.isSideChat)
        XCTAssertNil(receipt.threadID)
        XCTAssertEqual(receipt.status, .complete)
        XCTAssertEqual(receipt.route, .local)
        XCTAssertEqual(receipt.tokenUsage?.inputTokens, 11)
        XCTAssertNil(receipt.tokenUsage?.totalTokens)
        XCTAssertFalse(String(reflecting: receipt).contains("sentinel"))
    }

    func test73NSideChatHistorySurvivesKilledWriterAndFreshReader() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let ownerPath = fixture.root.appendingPathComponent("side-history-owner.json")
        try JSONEncoder().encode(fixture.owner).write(to: ownerPath, options: .atomic)
        let writer = try await runSideHistoryChild("writer", root: fixture.root)
        XCTAssertEqual(writer & 0x7f, SIGKILL)
        let marker = fixture.root.appendingPathComponent("side-history.durable")
        XCTAssertEqual(try Data(contentsOf: marker), Data("durable".utf8))
        let reader = try await runSideHistoryChild("reader", root: fixture.root)
        XCTAssertEqual(reader, 0)
        let relativePath = "agent-run-history/runs.json"
        let bytes = try Data(contentsOf: fixture.root.appendingPathComponent(relativePath))
        let document = try JSONDecoder().decode(NativeAgentRunLedgerDocument.self, from: bytes)
        XCTAssertTrue(document.mainRoutes.isEmpty, "Side Chat never records the parent chat's identity")
        XCTAssertEqual(document.sideRuns.values.filter { $0.status == .complete }.count, 1)
        let interrupted = try XCTUnwrap(document.sideRuns["pending-fixture"])
        XCTAssertEqual(interrupted.status, .interrupted)
        XCTAssertNil(interrupted.completedAtMilliseconds)
        XCTAssertNil(interrupted.tokenUsage)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("sentinel"))
        print("73N Side Chat proof: an owned SIGKILL writer and a fresh reader recovered complete and interrupted metadata-only rows")
    }

    private func runSideHistoryChild(_ role: String, root: URL) async throws -> Int32 {
        let childLog = root.appendingPathComponent("side-history-" + role + ".log")
        XCTAssertTrue(FileManager.default.createFile(atPath: childLog.path, contents: nil))
        let output = try FileHandle(forWritingTo: childLog)
        defer { try? output.close() }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var executable = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&executable, &size) == 0 else { throw POSIXError(.ENOENT) }
        let path = executable.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return try await runArchiveEvidenceChild(executable: path,
            arguments: ["-XCTest", "NativeChatFolderServiceTests/test73NSideHistoryCrashWorker",
                        Bundle(for: Self.self).bundleURL.path],
            environment: ["PATH": "/usr/bin:/bin", "FUSION_SIDE_HISTORY_CRASH_ROLE": role,
                          "FUSION_SIDE_HISTORY_CRASH_ROOT": root.path],
            log: output, timeout: 25)
    }

    func test73NSideHistoryCrashWorker() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let role = environment["FUSION_SIDE_HISTORY_CRASH_ROLE"],
              let path = environment["FUSION_SIDE_HISTORY_CRASH_ROOT"] else { return }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard root.deletingLastPathComponent().path == "/private/tmp",
              root.lastPathComponent.hasPrefix("fusion-folder-service-"),
              role == "writer" || role == "reader" else { throw NativeChatLibraryError.unsafeStorage }
        let owner = try JSONDecoder().decode(LocalProfileID.self,
            from: Data(contentsOf: root.appendingPathComponent("side-history-owner.json")))
        let library = NativeChatLibraryService(ownerID: owner, profile: FolderProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)
        let ledger = NativeAgentRunHistoryLedger(rootURL: root, ownerID: owner)
        try await ledger.load()
        library.agentRunHistory = ledger
        if role == "writer" {
            let completed = try await performSyntheticSideChat(library, root: root)
            XCTAssertEqual(completed.status, .complete)
            _ = try await ledger.beginSideChat(requestID: "pending-fixture", provider: .developerDefault)
            try Data("durable".utf8).write(to: root.appendingPathComponent("side-history.durable"), options: .atomic)
            _ = Darwin.kill(Darwin.getpid(), SIGKILL)
            Darwin._exit(2)
        }
        let rows = try await library.executionHistory()
        XCTAssertEqual(rows.count, 2)
        let completed = try XCTUnwrap(rows.first { $0.status == .complete })
        XCTAssertEqual(completed.tokenUsage?.inputTokens, 11)
        XCTAssertEqual(completed.route, .local)
        XCTAssertEqual(rows.first { $0.executionID == "pending-fixture" }?.status, .interrupted)
        XCTAssertTrue(rows.allSatisfy { $0.isSideChat && $0.threadID == nil && $0.tools.isEmpty })
        for thread in library.threads {
            let page = try await library.readOnlyArchivePage(threadID: thread.id, before: nil)
            XCTAssertEqual(page.chunk.messages, [], "A relaunched chat library has no Side Chat transcript")
        }
    }

    private func performSyntheticSideChat(_ library: NativeChatLibraryService,
                                          root: URL) async throws -> NativeAgentRunHistoryRow {
        let thread = try await library.createThread()
        let runtime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "synthetic answer sentinel", finishReason: "stop",
                usage: try? NativeRuntimeTokenUsage(inputTokens: 11, outputTokens: 3))])
        }
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: .developerDefault)
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        let paneID = workspace.layout.focusedPaneID
        try await eventually { workspace.canOpenSideChat(from: paneID) }
        await workspace.openSideChat(from: paneID)?.value
        let before = try profileTree(root).filter { !$0.key.hasPrefix("/agent-run-history") }
        let side = try XCTUnwrap(workspace.sideChat?.pane)
        side.draft = "synthetic prompt sentinel"
        XCTAssertTrue(side.send())
        try await eventually { side.sideChatCanKeep }
        await workspace.closeSideChat()?.value
        XCTAssertEqual(try profileTree(root).filter { !$0.key.hasPrefix("/agent-run-history") }, before,
            "Only the execution history ledger changes during Side Chat")
        XCTAssertEqual(library.thread(id: thread.id)?.messages, [])
        let history = try await library.executionHistory()
        XCTAssertEqual(history.count, 1)
        return try XCTUnwrap(history.first)
    }

    func testNewEmptyChatOpensBlankSideChatWithDefaultModel() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let provider = NativeLocalModelProvider(kind: .custom, providerId: "custom",
            modelId: "fixture-empty", baseUrl: "http://127.0.0.1:1/v1")
        let runtime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "Fixture answer", finishReason: "stop", usage: nil)])
        }
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
            chatConfiguration: { .init(provider: provider) })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let blankPaneID = workspace.layout.focusedPaneID
        XCTAssertNil(workspace.chatStore(for: blankPaneID)?.selectedThreadID)
        await (try XCTUnwrap(workspace.openSideChat(from: blankPaneID))).value
        XCTAssertNotNil(workspace.sideChat)
        XCTAssertTrue(library.threads.isEmpty)
        await workspace.closeSideChat()?.value
        workspace.createChat()
        let paneID = workspace.layout.focusedPaneID
        let parent = try XCTUnwrap(workspace.chatStore(for: paneID))
        try await eventually { parent.selectedThreadID != nil && parent.folderThreadIsHydrated }
        XCTAssertTrue(parent.messages.isEmpty)
        let original = library.threads

        XCTAssertTrue(workspace.canOpenSideChat(from: paneID))
        await (try XCTUnwrap(workspace.openSideChat(from: paneID))).value
        let side = try XCTUnwrap(workspace.sideChat?.pane)
        side.draft = "Fixture prompt"
        XCTAssertTrue(side.send())
        try await eventually { side.sideChatCanKeep }
        let turn = try XCTUnwrap(runtime.preparations.first?.request)
        XCTAssertEqual(turn.provider, provider)
        XCTAssertTrue(turn.history.isEmpty)
        XCTAssertEqual(library.threads, original)
        await (try XCTUnwrap(workspace.keepSideChat())).value
        let kept = try XCTUnwrap(library.threads.first { thread in !original.contains(where: { $0.id == thread.id }) })
        XCTAssertNil(kept.lineage)
        let (_, transcript) = try await library.portableTranscript(threadID: kept.id)
        XCTAssertEqual(transcript.map(\.content), ["Fixture prompt", "Fixture answer"])
        XCTAssertEqual(library.threads.first { $0.id == original.first?.id }, original.first)
    }

    func testClickFocusesSideChatComposerWhenItIsTheOnlyWorkTab() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        try await assertSideChatComposerReceivesClick(withOtherTabs: false)
    }

    func testClickFocusesSideChatComposerWithCodeAndBrowserTabs() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        try await assertSideChatComposerReceivesClick(withOtherTabs: true)
    }

    private func assertSideChatComposerReceivesClick(withOtherTabs: Bool) async throws {
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let provider = NativeLocalModelProvider(kind: .litellm, providerId: "litellm",
            modelId: "fixture-side-chat", baseUrl: "http://127.0.0.1:1/v1")
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() },
            chatProvider: provider, chatConfiguration: { .init(provider: provider) })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let parent = workspace.layout.workPanel.primaryPaneID
        if withOtherTabs {
            workspace.add(.code)
            workspace.add(.browser)
            workspace.focus(parent)
        }
        XCTAssertEqual(workspace.layout.workTabs.count, withOtherTabs ? 2 : 0)
        if !withOtherTabs { XCTAssertNil(workspace.layout.workPanel.selectedTabID) }

        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace, chats: library)
        let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 1_220, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Side Chat click \(UUID())"
        let root = try XCTUnwrap(window.contentView)
        // The workspace canvas lives next to a sidebar in the actual app.
        container.frame = NSRect(x: 180, y: 0, width: 1_040, height: 700)
        root.addSubview(container)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        root.layoutSubtreeIfNeeded()

        container.workPanelTabBar.setNewTabVisible(true)
        await (try XCTUnwrap(workspace.openSideChat(from: parent))).value
        container.configure(workspace: workspace)
        root.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(container.isSideChatVisible)
        let sideHost = try XCTUnwrap(container.subviews.first {
            String(describing: type(of: $0)).contains("NativeSideChatView")
        })
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let editors = descendants(sideHost).compactMap { $0 as? NSTextView }.filter(\.isEditable)
        let fields = descendants(sideHost).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        XCTAssertEqual(editors.count + fields.count, 1, "Side Chat must expose exactly one editable composer")
        let composer = try XCTUnwrap((editors.first as NSView?) ?? fields.first)
        let point = composer.convert(NSPoint(x: composer.bounds.midX, y: composer.bounds.midY), to: nil)
        let hit = try XCTUnwrap(root.hitTest(root.convert(point, from: nil)))
        guard hit === sideHost || hit.isDescendant(of: sideHost) else {
            let direct = sideHost.hitTest(container.convert(point, from: nil))
            return XCTFail("Side Chat’s composer point hit \(type(of: hit)). Direct host hit: \(direct.map { String(describing: type(of: $0)) } ?? "none").")
        }

        func clickEvent(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        window.makeFirstResponder(nil)
        window.postEvent(try clickEvent(.leftMouseUp), atStart: true)
        // The hosted XCTest process can be inactive even with a visible window.
        if composer is NSTextView { window.becomeKey() }
        window.sendEvent(try clickEvent(.leftMouseDown))
        if let textView = composer as? NSTextView {
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertIdentical(window.firstResponder, textView, "The click must focus the TextEditor's actual NSTextView")
        } else {
            let field = try XCTUnwrap(composer as? NSTextField)
            let editor = try XCTUnwrap(field.currentEditor(), "The click must open the composer's field editor.")
            XCTAssertIdentical(window.firstResponder, editor)
        }
    }

    func test75YHostedSideChatReturnAndMessageAlignment() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let thread = try await library.createThread()
#if DEBUG
        var messageFrames: [UUID: CGRect] = [:]
        let priorFrameObserver = NativeSideChatView.messageFrameDidChange
        NativeSideChatView.messageFrameDidChange = { id, frame in messageFrames[id] = frame }
        defer { NativeSideChatView.messageFrameDidChange = priorFrameObserver }
#endif
        let probe = AutomaticMemoryRunProbe(events: [
            .completed(text: "Synthetic answer", finishReason: "stop", usage: nil)
        ], holdEvents: true)
        let runtime = AutomaticMemoryRuntime(probes: [probe])
        let provider = NativeLocalModelProvider(kind: .litellm, providerId: "litellm",
            modelId: "fixture-side-chat", baseUrl: "http://127.0.0.1:1/v1")
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
            chatConfiguration: { .init(provider: provider) })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        let parent = workspace.layout.focusedPaneID
        try await eventually { workspace.canOpenSideChat(from: parent) }

        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace, chats: library)
        let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 1_220, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.title = "Side Chat keyboard \(UUID())"
        let root = try XCTUnwrap(window.contentView)
        container.frame = NSRect(x: 180, y: 0, width: 1_040, height: 700)
        root.addSubview(container)
        window.makeKeyAndOrderFront(nil)
        defer { probe.forceSettlement(); window.orderOut(nil); _ = workspace.finishNativeClose() }
        container.workPanelTabBar.setNewTabVisible(true)
        await (try XCTUnwrap(workspace.openSideChat(from: parent))).value
        container.configure(workspace: workspace)
        root.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        root.layoutSubtreeIfNeeded()
        let sideHost = try XCTUnwrap(container.subviews.first {
            String(describing: type(of: $0)).contains("NativeSideChatView")
        })
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let textView = descendants(sideHost).compactMap { $0 as? NSTextView }.first { $0.isEditable }
        let field = descendants(sideHost).compactMap { $0 as? NSTextField }.first { $0.isEditable }
        let composer = try XCTUnwrap((textView as NSView?) ?? field)
        let monitor = descendants(sideHost).compactMap { $0 as? ChatComposerReturnMonitor.MarkerView }.first
        XCTAssertTrue(window.makeFirstResponder(composer))
        let editor = try XCTUnwrap(textView ?? (field?.currentEditor() as? NSTextView),
            "The hosted composer must have a real first-responder NSTextView")
        XCTAssertIdentical(window.firstResponder, editor)
        let side = try XCTUnwrap(workspace.sideChat?.pane)

        func key(_ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        }

        side.draft = "Hi"
        root.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        let firstReturn = try key()
        if let monitor {
            XCTAssertNil(monitor.handle(firstReturn), "Plain Return should be consumed by Side Chat")
        } else {
            // The pre-75Y axis-vertical TextField has no monitor. Deliver the
            // same native key to its actual field editor to prove the RED send failure.
            window.sendEvent(firstReturn)
        }
        let sendDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while runtime.prepareCount == 0 && ContinuousClock.now < sendDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(runtime.prepareCount, 1, "Plain Return must dispatch exactly one Side Chat prompt")
        guard runtime.prepareCount == 1 else { return }
        try await eventually { side.isRunning }
        XCTAssertEqual(side.messages.filter { $0.role == .user }.map(\.content), ["Hi"])
        XCTAssertEqual(side.draft, "", "A dispatched prompt must clear the composer")

        side.draft = "Keep this while replying"
        let busyReturn = try key()
        if let monitor {
            XCTAssertNil(monitor.handle(busyReturn), "Return during a reply must not insert a newline")
        } else {
            window.sendEvent(busyReturn)
        }
        XCTAssertEqual(runtime.prepareCount, 1, "Return during a reply must not dispatch another request")
        XCTAssertEqual(side.messages.filter { $0.role == .user }.map(\.content), ["Hi"])
        XCTAssertEqual(side.draft, "Keep this while replying")

        await fulfillment(of: [probe.started], timeout: 3)
        probe.releaseEvents()
        try await eventually { !side.isRunning && side.messages.contains { $0.role == .assistant && $0.content == "Synthetic answer" } }
        let answer = try XCTUnwrap(side.messages.first { $0.role == .assistant && $0.content == "Synthetic answer" })
        let prepared = try XCTUnwrap(runtime.preparations.first?.request)
        XCTAssertEqual(side.answeringModel(for: answer.id), prepared.provider.modelId,
            "A selected explicit model must caption the Side Chat answer")
        side.draft = "Line one"
        root.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        let shifted = try key(.shift)
        if let monitor { XCTAssertNotNil(monitor.handle(shifted), "Shift+Return belongs to the text editor") }
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.keyDown(with: shifted)
        try await eventually { side.draft == "Line one\n" }
        XCTAssertEqual(runtime.prepareCount, 1)
        XCTAssertEqual(side.messages.filter { $0.role == .user }.map(\.content), ["Hi"])

        root.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
#if DEBUG
        let prompt = try XCTUnwrap(side.messages.first { $0.role == .user && $0.content == "Hi" })
        try await eventually { messageFrames[prompt.id] != nil && messageFrames[answer.id] != nil }
        let user = try XCTUnwrap(messageFrames[prompt.id], "User message must expose a rendered frame")
        let assistant = try XCTUnwrap(messageFrames[answer.id], "Assistant message must expose a rendered frame")
        XCTAssertGreaterThan(user.width, 0)
        XCTAssertGreaterThan(assistant.width, 0)
        XCTAssertGreaterThan(user.midX, assistant.midX + 24,
            "A short user message should sit toward the trailing edge")
        XCTAssertGreaterThan(user.minX, assistant.minX + 24,
            "Assistant text should start on the leading edge")
        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        // SwiftUI global coordinates include the title bar above the cached content view.
        let contentY = user.midY - (window.frame.height - root.bounds.height)
        let y = Int(contentY * CGFloat(bitmap.pixelsHigh) / root.bounds.height)
        func red(at horizontalPosition: CGFloat) throws -> CGFloat {
            let x = Int(horizontalPosition * CGFloat(bitmap.pixelsWide) / root.bounds.width)
            let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y),
                "No pixel at (\(x), \(y)) of \(bitmap.pixelsWide) × \(bitmap.pixelsHigh). User row: \(user).")
            let pixel = try XCTUnwrap(color.usingColorSpace(.sRGB))
            return pixel.redComponent
        }
        let bubble = try red(at: user.midX)
        let transcript = try red(at: user.minX - Spectrum.Space.md)
        XCTAssertGreaterThan(bubble, transcript + 0.03,
            "The rendered bubble fill must stand out from the dark transcript")
#endif
        await workspace.closeSideChat()?.value
    }

    func testAskInSideChatDeckUsesTheDisplayedChatAndRetainsAdmissionChecks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.nativeCompositionIsClear = { true }
        defer { _ = workspace.finishNativeClose() }
        func sideChatAction() throws -> WorkspaceDeckAction {
            let actions = WorkspaceCommands.commandDeckActions(for: workspace, openSettings: { _ in }, openNewWindow: {})
            let matches = WorkspaceDeckAction.matches(actions, query: "Ask in Side Chat")
            XCTAssertEqual(matches.count, 1)
            return try XCTUnwrap(matches.first)
        }

        let unavailable = try sideChatAction()
        XCTAssertFalse(unavailable.isEnabled)
        let shortcut = try XCTUnwrap(unavailable.shortcut)
        XCTAssertEqual(shortcut.hint, "⌥⌘S")
        XCTAssertEqual(WorkspaceShortcut.allCases.filter { $0.hint == shortcut.hint }.count, 1)

        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let thread = try await library.createThread()
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: thread.id)
        let parentID = workspace.layout.focusedPaneID
        try await eventually { workspace.canOpenSideChat(from: parentID) }
        let enabled = try sideChatAction()
        XCTAssertTrue(enabled.isEnabled)
        enabled.run()
        try await eventually { workspace.sideChat?.parentPaneID == parentID }
        XCTAssertTrue(workspace.layout.workTabs.isEmpty)
        let side = try XCTUnwrap(workspace.sideChat?.pane)
        workspace.setPanelSideChatPresented(true)
        workspace.setPanelCollapsed(true)
        XCTAssertFalse(workspace.isWorkPanelShown)
        XCTAssertTrue(workspace.isSummaryPanelCollapsed, "Hide must not replace a sole Side Chat with the summary")
        XCTAssertTrue(workspace.sideChat?.pane === side)
        workspace.setPanelCollapsed(false)
        XCTAssertTrue(workspace.isPanelSideChatPresented)
        XCTAssertTrue(workspace.sideChat?.pane === side)
        await workspace.closeSideChat()?.value

        workspace.add(.code)
        XCTAssertNotEqual(workspace.layout.focusedPaneID, parentID)
        XCTAssertTrue(workspace.isPaneVisible(parentID))
        let displayed = try sideChatAction()
        XCTAssertTrue(displayed.isEnabled)
        workspace.setWorkPanelCompactMode(true)
        XCTAssertFalse(workspace.isPaneVisible(parentID))
        XCTAssertFalse(try sideChatAction().isEnabled)
        displayed.run()
        XCTAssertNil(workspace.sideChat, "A stale Deck action must not use a hidden chat")
        workspace.setWorkPanelCompactMode(false)
        try sideChatAction().run()
        try await eventually { workspace.sideChat?.parentPaneID == parentID }
        await workspace.closeSideChat()?.value

        workspace.focus(parentID)
        workspace.setNewTabPagePresented(true)
        let focused = try sideChatAction()
        XCTAssertTrue(focused.isEnabled)
        focused.run()
        XCTAssertFalse(workspace.isNewTabPagePresented)
        try await eventually { workspace.sideChat?.parentPaneID == parentID }
        XCTAssertFalse(try sideChatAction().isEnabled)
        await workspace.closeSideChat()?.value
    }

    func testSideChatRightPanelTabKeepsItsVolatilePaneAndClosesIt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let seeded = try await seed(store: store, owner: fixture.owner, count: 2)
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let provider = NativeLocalModelProvider(kind: .custom, providerId: "custom",
            modelId: "fixture-side-chat", baseUrl: "http://127.0.0.1:1/v1")
        let workspace = WorkspaceStore(makeChatRuntime: { AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [])
        } }, chatProvider: provider, chatConfiguration: { .init(provider: provider) })
        workspace.nativeCompositionIsClear = { true }
        XCTAssertFalse(workspace.canOpenSideChat(from: workspace.layout.focusedPaneID))
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: seeded.id)
        workspace.add(.chat)
        workspace.selectChat(threadID: seeded.id)
        let parentPaneID = workspace.layout.focusedPaneID
        try await eventually { workspace.canOpenSideChat(from: parentPaneID) }
        workspace.setNewTabPagePresented(true)
        XCTAssertFalse(workspace.isPaneVisible(parentPaneID))
        XCTAssertTrue(workspace.canOpenSideChat(from: parentPaneID))
        workspace.setNewTabPagePresented(false)
        let open = try XCTUnwrap(workspace.openSideChat(from: parentPaneID))
        await open.value
        let side = try XCTUnwrap(workspace.sideChat)
        let container = NativePaneScrollView.PaneScrollContainer(workspace: workspace, chats: library,
            models: NativeModelConnectionStore(), chatModels: NativeChatModelSelectionStore(),
            codex: NativeCodexSubscriptionStore(), claude: NativeClaudeSubscriptionStore())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 650),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.orderOut(nil) }
        container.configure(workspace: workspace)
        container.layoutSubtreeIfNeeded()
        XCTAssertTrue(container.isSideChatVisible)
        let tab = try XCTUnwrap(container.workPanelTabBar.subviews.compactMap { $0 as? NSButton }
            .first { $0.title == "Side Chat" })
        XCTAssertEqual(tab.accessibilityValue() as? String, "Selected work tab")
        let closeButton = try XCTUnwrap(container.workPanelTabBar.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Close Side Chat work tab" })
        for width: CGFloat in [1_200, 860] {
            window.setContentSize(NSSize(width: width, height: 650))
            container.layoutSubtreeIfNeeded()
            XCTAssertTrue(container.isSideChatVisible)
            XCTAssertFalse(closeButton.isHidden)
            XCTAssertFalse(closeButton.frame.isEmpty)
            XCTAssertEqual(closeButton.attributedTitle.string, "", "The close glyph must not draw a title")
            XCTAssertEqual(closeButton.imagePosition, .imageOnly)
            XCTAssertNotNil(closeButton.image)
            XCTAssertEqual(closeButton.frame.maxX, tab.frame.maxX)
        }
        let hidePanel = try XCTUnwrap(container.workPanelTabBar.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityLabel() == "Collapse work panel" })
        side.pane.draft = "Keep this draft when hidden"
        hidePanel.performClick(nil)
        container.configure(workspace: workspace)
        container.layoutSubtreeIfNeeded()
        XCTAssertFalse(container.isSideChatVisible)
        XCTAssertTrue(workspace.sideChat?.pane === side.pane)
        workspace.setPanelCollapsed(false)
        container.configure(workspace: workspace)
        container.layoutSubtreeIfNeeded()
        XCTAssertTrue(container.isSideChatVisible)
        XCTAssertTrue(workspace.sideChat?.pane === side.pane)
        XCTAssertEqual(workspace.sideChat?.pane.draft, "Keep this draft when hidden")
        container.workPanelTabBar.setNewTabVisible(true)
        container.layoutSubtreeIfNeeded()
        XCTAssertFalse(container.isSideChatVisible)
        tab.performClick(nil)
        container.configure(workspace: workspace)
        container.layoutSubtreeIfNeeded()
        XCTAssertTrue(container.isSideChatVisible)
        XCTAssertTrue(workspace.sideChat?.pane === side.pane)
        let close = try XCTUnwrap(workspace.closeSideChat())
        await close.value
        container.configure(workspace: workspace)
        container.layoutSubtreeIfNeeded()
        XCTAssertFalse(container.isSideChatVisible)
        XCTAssertFalse(container.workPanelTabBar.showsSideChatTab)
        XCTAssertEqual(workspace.focusedChatThreadID, seeded.id)
    }

    func testModelSwitchInSideChatKeepsParentChoiceAndRoutesNextSend() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let usageRoot = try ProjectDirectoryFixture()
        defer { try? usageRoot.remove() }
        let storage = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let parent = try await seed(store: storage, owner: fixture.owner, count: 2)
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let usage = NativeModelUsageStore(rootURL: usageRoot.root, ownerID: fixture.owner)
        await usage.load()
        library.modelUsage = usage
        let suite = "fusion-side-chat-switch-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(), vault: PerChatEmptyVault())
        await local.load()
        try await local.save(kind: .custom, baseURL: "http://127.0.0.1:31031/v1",
            modelID: "fixture-local", apiKeyUpdate: .unchanged)
        let choices = NativeChatModelSelectionStore(defaults: defaults)
        choices.load(local: local)
        try choices.selectProvider(.custom)
        try choices.initializeLibrary(library)
        let codexRuntime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "Codex fixture answer", finishReason: "stop", usage: nil)])
        }
        let localRuntime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "Local fixture answer", finishReason: "stop", usage: nil)])
        }
        let workspace = WorkspaceStore(makeChatRuntime: { localRuntime })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.bindChatModels(choices, local: local,
            codex: NativeCodexSubscriptionStore(), claude: NativeClaudeSubscriptionStore())
        let codex = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "fixture-codex", baseUrl: "")
        let codexTicket = UUID().uuidString
        workspace.subscriptionSideChatRoute = { _ in
            (.init(provider: codex, subscriptionConnectionID: codexTicket), codexRuntime)
        }
        workspace.selectChat(threadID: parent.id)
        let paneID = workspace.layout.focusedPaneID
        try await eventually {
            workspace.chatStore(for: paneID)?.messages.count == 2 && workspace.canOpenSideChat(from: paneID)
        }
        let before = try profileTree(fixture.root)
        let saved = defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey)
        await (try XCTUnwrap(workspace.openSideChat(from: paneID))).value
        let side = try XCTUnwrap(workspace.sideChat)
        XCTAssertEqual(choices.provider(for: side.modelKey), .custom)
        side.pane.draft = "Fixture local prompt"
        XCTAssertTrue(side.pane.send())
        try await eventually { side.pane.sideChatCanKeep }
        XCTAssertEqual(localRuntime.preparations.first?.request.provider.kind, .custom)
        XCTAssertEqual(usage.currentMonth.requests, 1)
        await usage.flush()
        let usageBeforeSubscription = try profileTree(usageRoot.root)

        try choices.selectProvider(.codex, for: side.modelKey)
        side.pane.draft = "Fixture Codex prompt"
        XCTAssertTrue(side.pane.send())
        try await eventually { side.pane.sideChatCanKeep }
        let turn = try XCTUnwrap(codexRuntime.preparations.first?.request)
        XCTAssertEqual(turn.provider, codex)
        XCTAssertEqual(turn.history.suffix(2).map(\.content), ["Fixture local prompt", "Local fixture answer"])
        XCTAssertEqual(defaults.data(forKey: NativeChatModelSelectionStore.chatPreferencesKey), saved)
        XCTAssertEqual(choices.provider(for: .init(ownerID: library.ownerID, threadID: parent.id)), .custom)

        await workspace.closeSideChat()?.value
        XCTAssertNil(choices.choices(for: side.modelKey))
        XCTAssertEqual(try profileTree(fixture.root), before)
        XCTAssertEqual(usage.currentMonth.requests, 1)
        XCTAssertEqual(try profileTree(usageRoot.root), usageBeforeSubscription)
    }

    func testUnqualifiedSubscriptionSideChatLeavesProfileAndRuntimeUntouched() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let seeded = try await seed(store: store, owner: fixture.owner, count: 2)
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()

        for kind: NativeLocalProviderKind in [.codex, .claude] {
            let runtime = AutomaticMemoryRuntime { _ in AutomaticMemoryRunProbe(events: []) }
            let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue,
                modelId: "fixture-subscription", baseUrl: "")
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                chatConfiguration: { .init(provider: provider, subscriptionConnectionID: UUID().uuidString) })
            workspace.nativeCompositionIsClear = { true }
            workspace.bindChatLibrary(library)
            workspace.selectChat(threadID: seeded.id)
            let paneID = workspace.layout.focusedPaneID
            try await eventually {
                workspace.chatStore(for: paneID)?.messages.count == 2 && workspace.canOpenSideChat(from: paneID)
            }
            let before = try profileTree(fixture.root)

            XCTAssertTrue(workspace.canOpenSideChat(from: paneID), "\(kind)")
            await (try XCTUnwrap(workspace.openSideChat(from: paneID))).value
            let side = try XCTUnwrap(workspace.sideChat)
            XCTAssertEqual(workspace.sideChatConnectionNotice(for: side.modelKey),
                "Connect \(kind.displayName) in Settings.")
            side.pane.draft = "Fixture disconnected prompt"
            XCTAssertFalse(side.pane.send())
            XCTAssertTrue(runtime.preparations.isEmpty)
            await workspace.closeSideChat()?.value
            XCTAssertNil(workspace.sideChat)
            XCTAssertEqual(try profileTree(fixture.root), before)
        }
    }

    func testConnectedSubscriptionSideChatUsesOwnedRunAndLeavesProfileUnchanged() async throws {
        for kind: NativeLocalProviderKind in [.codex, .claude] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
            let seeded = try await seed(store: store, owner: fixture.owner, count: 8)
            let snapshot = try await store.metadata(threadID: seeded.id)
            let covered = try await store.captureContext(threadID: seeded.id, expectedRevision: snapshot.revision,
                maximumMessages: 2, maximumUTF8Bytes: 8_192)
            let summary = try await store.commitContext(capture: covered, summary: "Fixture preview summary",
                createdAtMilliseconds: 20_000)
            let expected = try await store.captureContext(threadID: seeded.id, expectedRevision: snapshot.revision,
                maximumMessages: 60, maximumUTF8Bytes: 65_536)
            let library = fixture.service(profile: FolderProfile(fixture.owner))
            await library.load()
            let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue,
                modelId: kind == .claude ? "default" : "fixture-preview", baseUrl: "")
            let runtime = AutomaticMemoryRuntime { _ in
                AutomaticMemoryRunProbe(events: [.completed(text: "Fixture preview answer", finishReason: "stop", usage: nil)])
            }
            let workspace = WorkspaceStore(chatProvider: provider)
            let configuration = NativeModelConfiguration(provider: provider, subscriptionConnectionID: UUID().uuidString)
            workspace.subscriptionSideChatRoute = { _ in (configuration, runtime) }
            workspace.nativeCompositionIsClear = { true }
            workspace.bindChatLibrary(library)
            workspace.selectChat(threadID: seeded.id)
            let paneID = workspace.layout.focusedPaneID
            try await eventually {
                workspace.chatStore(for: paneID)?.messages.count == 8 && workspace.canOpenSideChat(from: paneID)
            }
            let before = try profileTree(fixture.root)
            XCTAssertTrue(workspace.canOpenSideChat(from: paneID))
            let opening = try XCTUnwrap(workspace.openSideChat(from: paneID))
            await opening.value
            let side = try XCTUnwrap(workspace.sideChat?.pane)
            side.draft = "Fixture preview prompt"
            XCTAssertTrue(side.send(), "\(kind): \(side.errorMessage ?? "no failure message")")
            try await eventually { side.sideChatCanKeep }
            let preparation = try XCTUnwrap(runtime.preparations.first)
            XCTAssertEqual(runtime.preparations.count, 1)
            XCTAssertEqual(preparation.request.subscriptionConnectionID, configuration.subscriptionConnectionID)
            XCTAssertEqual(preparation.request.history, [NativeChatContextAssembly.message(for: summary)] +
                expected.messages.map { .init(role: $0.role == .user ? .user : .assistant, content: $0.content) })
            XCTAssertFalse(preparation.hadToolHandler || preparation.hadWorkspaceBinding || preparation.hadSubscriptionBinding)
            XCTAssertNil(preparation.request.browserBinding)
            XCTAssertEqual(side.messages.map(\.content), ["Fixture preview prompt", "Fixture preview answer"])
            await workspace.closeSideChat()?.value
            XCTAssertNil(workspace.sideChat)
            XCTAssertTrue(workspace.canOpenSideChat(from: paneID))
            XCTAssertEqual(try profileTree(fixture.root), before)
        }
    }

    func testSideChatUsesAndKeepsTheParentsRecordedToolHistory() async throws {
        for kind in [NativeLocalProviderKind.llamacpp, .litellm, .openai, .codex, .claude] {
            try await assertSideChatUsesAndKeepsTheParentsRecordedToolHistory(kind: kind)
        }
    }

    private func assertSideChatUsesAndKeepsTheParentsRecordedToolHistory(kind: NativeLocalProviderKind) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let coveredPrompt = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Earlier question.", createdAtMilliseconds: 2_000)
        let coveredAnswer = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "Earlier answer.", createdAtMilliseconds: 3_000)
        let unfinishedPrompt = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Unfinished question.", createdAtMilliseconds: 4_000)
        let inherited = try NativeChatInheritedResponseContext(userMessageID: unfinishedPrompt.id,
            sourceThreadID: UUID(), sourceUserMessageID: UUID(), sourceExecutionID: "earlier-attempt",
            sourceSequence: 1, status: .cancelled, content: "Unfinished draft from an earlier branch.",
            isTruncated: false, providerKind: kind.rawValue, providerID: kind.rawValue, modelID: "fixture-side-chat")
        let parent = try await store.create(metadata: .init(ownerID: fixture.owner,
            title: "Fixture parent", createdAtMilliseconds: 1_000, inheritedResponseContexts: [inherited]),
            initialRecords: [
                .init(messages: [coveredPrompt, coveredAnswer], updatedAtMilliseconds: 3_000),
                .init(messages: [unfinishedPrompt], updatedAtMilliseconds: 4_000)
            ]).metadata
        let metadata = try await store.metadata(threadID: parent.id)
        let covered = try await store.captureContext(threadID: parent.id, expectedRevision: metadata.revision,
            maximumMessages: 2, maximumUTF8Bytes: 8_192)
        let summary = try await store.commitContext(capture: covered, summary: "Fixture parent checkpoint",
            createdAtMilliseconds: 20_000)
        let prompt = "What did you just change?"
        let source: NativeChatThreadRecord
        let keptID: UUID
        do {
            let library = fixture.service(profile: FolderProfile(fixture.owner))
            await library.load()
            try await library.hydrateFolderThread(parent.id)
            let owner = NativeChatRunOwner(paneID: UUID(), threadID: parent.id,
                selectionGeneration: 1, requestID: UUID().uuidString.lowercased())
            let provider = NativeLocalModelProvider(kind: kind, providerId: kind.rawValue,
                modelId: kind == .claude ? "default" : "fixture-side-chat",
                baseUrl: kind.isSubscription ? "" : kind.publicAPIEndpoint ?? "http://127.0.0.1:1/v1")
            try library.reserveRun(owner)
            _ = try await library.beginExecution(prompt: "Read the README and update the distances.",
                userMessageID: UUID(), assistantMessageID: UUID(), provider: provider, owner: owner)
            for (name, path, result) in [
                ("readFile", "README.md", "The distances are stored in kilometers."),
                ("editFile", "src/format.ts", "The formatter now appends km.")
            ] {
                let id = UUID().uuidString.lowercased()
                _ = try await library.beginToolCall(owner: owner, callID: id, toolName: name, relativePath: path)
                _ = try await library.recordToolOutcome(owner: owner, callID: id, outcome: .init(
                    status: .completed, observedAtMilliseconds: NativeChatMessageRecord.milliseconds(Date()),
                    output: .init(observedUTF8: result)))
                _ = try await library.resolveToolDelivery(owner: owner, callID: id, delivery: .delivered)
            }
            source = try await library.completeExecution(text: "Updated the formatter.", finishReason: "stop",
                usage: nil, owner: owner)
            library.releaseRun(owner)
            let expected = try [NativeChatContextAssembly.message(for: summary)] +
                NativeChatRequestHistoryProjector.history(from: source, excludingPromptMessageID: nil,
                    prompt: prompt, includingMessageIDs: Set(source.messages.dropFirst(2).map(\.id)))
            XCTAssertTrue(expected.contains { $0.content.contains(NativeChatToolHistoryContext.marker)
                && $0.content.contains("readFile") && $0.content.contains("editFile")
                && $0.content.contains("The formatter now appends km.") })
            let runtime = AutomaticMemoryRuntime { _ in
                AutomaticMemoryRunProbe(events: [.completed(text: "The formatter now appends km.",
                    finishReason: "stop", usage: nil)])
            }
            let configuration = NativeModelConfiguration(provider: provider,
                subscriptionConnectionID: kind.isSubscription ? UUID().uuidString : nil)
            let workspace = WorkspaceStore(makeChatRuntime: { runtime }, chatProvider: provider,
                chatConfiguration: { configuration })
            if kind.isSubscription { workspace.subscriptionSideChatRoute = { _ in (configuration, runtime) } }
            workspace.nativeCompositionIsClear = { true }
            workspace.bindChatLibrary(library)
            workspace.selectChat(threadID: parent.id)
            let paneID = workspace.layout.focusedPaneID
            try await eventually { workspace.canOpenSideChat(from: paneID) }
            let before = try profileTree(fixture.root)
            await (try XCTUnwrap(workspace.openSideChat(from: paneID))).value
            let side = try XCTUnwrap(workspace.sideChat?.pane)
            side.draft = prompt
            XCTAssertTrue(side.send(), "\(kind): \(side.errorMessage ?? "no failure message")")
            try await eventually { side.sideChatCanKeep }
            let prepared = try XCTUnwrap(runtime.preparations.first)
            XCTAssertEqual(prepared.request.history, expected, "Side Chat must see the same recorded tool evidence as the next parent turn")
            XCTAssertFalse(prepared.hadToolHandler || prepared.hadWorkspaceBinding || prepared.hadSubscriptionBinding)
            XCTAssertEqual(prepared.request.subscriptionConnectionID, configuration.subscriptionConnectionID)
            XCTAssertEqual(try profileTree(fixture.root), before)
            await (try XCTUnwrap(workspace.keepSideChat())).value
            keptID = try XCTUnwrap(library.threads.first { $0.id != parent.id }).id
            XCTAssertEqual(library.thread(id: parent.id), source)
        }
        let reopened = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let saved = try await reopened.snapshot(threadID: keptID)
        let replayed = try await reopened.captureContext(threadID: keptID, expectedRevision: saved.metadata.revision,
            maximumMessages: 60, maximumUTF8Bytes: 65_536)
        XCTAssertEqual(replayed.priorCheckpoint?.summary, summary.summary)
        XCTAssertEqual(replayed.contextThread.toolHistory, source.toolHistory)
        XCTAssertEqual(saved.page.records.reversed().flatMap(\.messages).map(\.content),
            source.messages.map(\.content) + [prompt, "The formatter now appends km."])
        XCTAssertEqual(saved.metadata.inheritedResponseContexts, [inherited])
        let sourceSnapshot = try await store.snapshot(threadID: parent.id)
        let committed = try XCTUnwrap(sourceSnapshot.page.records.first { $0.runReceipt != nil })
        let imported = try await store.transaction(threadID: keptID, id: committed.id)
        XCTAssertNotNil(imported)
        XCTAssertNil(imported?.runReceipt)
        XCTAssertNil(imported?.runRequestDigest)
    }

    func testKeepSideChatClonesOpeningPrefixAndPublishesVolatileMessages() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let seeded = try await seed(store: store, owner: fixture.owner, count: 8)
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let runtime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "Fixture side reply", finishReason: "stop", usage: nil)])
        }
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: seeded.id)
        let parentPaneID = workspace.layout.focusedPaneID
        try await eventually { workspace.canOpenSideChat(from: parentPaneID) }
        let opening = try XCTUnwrap(workspace.openSideChat(from: parentPaneID))
        await opening.value
        let side = try XCTUnwrap(workspace.sideChat)
        let source = try await store.snapshot(threadID: seeded.id)
        side.pane.draft = "Fixture side question"
        XCTAssertTrue(side.pane.send())
        try await eventually { side.pane.sideChatCanKeep }
        let keeping = try XCTUnwrap(workspace.keepSideChat())
        await keeping.value
        XCTAssertNil(workspace.sideChat)
        let branch = try XCTUnwrap(library.threads.first { $0.id != seeded.id })
        XCTAssertEqual(branch.lineage?.parentThreadID, seeded.id)
        XCTAssertEqual(branch.lineage?.parentMessageID, side.boundary)
        XCTAssertTrue(branch.executions.isEmpty)
        XCTAssertEqual(branch.messages.map(\.content),
            source.page.records.reversed().flatMap(\.messages).map(\.content) + ["Fixture side question", "Fixture side reply"])
        let unchanged = try await store.snapshot(threadID: seeded.id)
        XCTAssertEqual(unchanged, source)
    }

    func testKeepSideChatAfterBranchRenameArchiveRestoreAttachmentAndDeclinedEdit() async throws {
        try await assertKeepSideChatFromBranch(declinedEdit: true)
    }

    func testKeepSideChatAfterBranchRenameArchiveRestoreAndAttachmentWithoutReview() async throws {
        try await assertKeepSideChatFromBranch(declinedEdit: false)
    }

    private func assertKeepSideChatFromBranch(declinedEdit: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let original = try await seed(store: store, owner: fixture.owner, count: 4)
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        try await library.hydrateFolderThread(original.id)
        let runtime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "Separate answer", finishReason: "stop", usage: nil)])
        }
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: original.id)
        let paneID = workspace.layout.focusedPaneID
        try await eventually { workspace.focusedChatThreadID == original.id }
        let pane = try XCTUnwrap(workspace.chatStore(for: paneID))
        let boundary = try XCTUnwrap(library.thread(id: original.id)?.messages.last?.id)
        workspace.branchFromMessage(paneID: paneID, threadID: original.id,
            selectionGeneration: pane.selectionGeneration, messageID: boundary)
        try await eventually { library.threads.count == 2 && workspace.focusedChatThreadID != original.id }
        let branch = try XCTUnwrap(library.threads.first { $0.id != original.id })
        let renamed = try await library.rename(threadID: branch.id,
            expectedRevision: branch.revision, title: "Renamed fixture branch")
        try await library.setListFlag(threadID: branch.id, revision: renamed.revision, flag: .archived, value: true)
        let archived = try XCTUnwrap(library.thread(id: branch.id))
        try await library.setListFlag(threadID: branch.id, revision: archived.revision, flag: .archived, value: false)

        if declinedEdit {
            let editOwner = NativeChatRunOwner(paneID: paneID, threadID: branch.id,
                selectionGeneration: pane.selectionGeneration, requestID: UUID().uuidString.lowercased())
            try library.reserveRun(editOwner)
            _ = try await library.beginExecution(prompt: "Please make the edit.", userMessageID: UUID(),
                assistantMessageID: UUID(), provider: .developerDefault, owner: editOwner)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
                grantID: UUID().uuidString.lowercased(), toolName: "createFile",
                arguments: .init(path: "sample.txt", text: "fixture"))
            _ = try await library.beginToolCall(owner: editOwner, callID: call.callID,
                toolName: call.toolName, relativePath: call.arguments.path)
            let request = NativeChatToolReviewRequest(id: UUID(), selection: .init(
                requestID: UUID(), windowID: UUID(), profileID: fixture.owner, grantID: ProjectGrantID(),
                grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data("fixture root".utf8)),
                displayName: "Fixture", persistence: .sessionOnly), sessionEpoch: UUID(),
                action: try .init(toolName: call.toolName, relativePath: call.arguments.path,
                    proposedContent: .init(observedUTF8: "fixture")),
                approvalMode: .askForApproval, reason: .approvalMode)
            let review = try await library.prepareToolReview(owner: editOwner, call: call, request: request)
            try await library.resolveToolReview(owner: editOwner, review: review, disposition: .declined)
            _ = try await library.recordToolOutcome(owner: editOwner, callID: call.callID,
                outcome: .init(status: .failed, observedAtMilliseconds: NativeChatMessageRecord.milliseconds(Date())))
            _ = try await library.resolveToolDelivery(owner: editOwner, callID: call.callID, delivery: .delivered)
            let earlier = try await library.completeExecution(text: "The edit was declined.",
                finishReason: "stop", usage: nil, owner: editOwner)
            library.releaseRun(editOwner)
            XCTAssertEqual(earlier.toolHistory?.records.first?.review?.disposition, .declined)
        }

        let attachment = try NativeChatLocalAttachment(name: "trail.py", mediaType: "text/plain",
            byteCount: Data("print(1)".utf8).count, previewImage: nil)
        let attachmentOwner = NativeChatRunOwner(paneID: paneID, threadID: branch.id,
            selectionGeneration: pane.selectionGeneration, requestID: UUID().uuidString.lowercased())
        let pending = try library.makePendingBeginExecution(prompt: "Look at the attached file.",
            userMessageID: UUID(), assistantMessageID: UUID(), provider: .developerDefault, owner: attachmentOwner,
            composerAttachmentsIncluded: true,
            syncAttachments: [.init(fileName: attachment.name, size: Int64(attachment.byteCount))],
            localAttachments: [attachment])
        try library.reserveRun(attachmentOwner)
        _ = try await library.beginExecution(pending)
        let source = try await library.completeExecution(text: "Reviewed the attachment.",
            finishReason: "stop", usage: nil, owner: attachmentOwner)
        library.releaseRun(attachmentOwner)

        let before = try await store.snapshot(threadID: branch.id)
        try await eventually { workspace.canOpenSideChat(from: paneID) }
        await (try XCTUnwrap(workspace.openSideChat(from: paneID))).value
        let side = try XCTUnwrap(workspace.sideChat?.pane)
        side.draft = "Separate question"
        XCTAssertTrue(side.send())
        try await eventually { side.sideChatCanKeep }
        await (try XCTUnwrap(workspace.keepSideChat())).value
        XCTAssertNil(workspace.sideChat, workspace.errorMessage ?? "The saved Side Chat still occupies its pane")
        let kept = try XCTUnwrap(library.threads.first { $0.id != original.id && $0.id != branch.id })
        XCTAssertEqual(kept.lineage?.parentThreadID, branch.id)
        let reopened = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let saved = try await reopened.snapshot(threadID: kept.id)
        let projected = try NativeChatFolderThreadStorage.project(saved.metadata, saved.page.records)
        XCTAssertEqual(projected.toolHistory?.records.first?.outcome?.status, declinedEdit ? .denied : nil)
        XCTAssertNil(projected.toolHistory?.records.first?.review)
        let keptMessages = saved.page.records.reversed().flatMap(\.messages)
        XCTAssertEqual(keptMessages.map(\.content),
            source.messages.map(\.content) + ["Separate question", "Separate answer"])
        XCTAssertEqual(keptMessages.compactMap(\.localAttachments), [[attachment]])
        let originalBranch = try await store.snapshot(threadID: branch.id)
        XCTAssertEqual(originalBranch, before)
    }

    func testSideChatQuitAndReopenRequireProvenStandaloneCleanup() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let seeded = try await seed(store: store, owner: fixture.owner, count: 8)
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let probe = AutomaticMemoryRunProbe(events: [], holdEvents: true, cleanupState: .pending)
        let runtime = AutomaticMemoryRuntime(probes: [probe])
        let workspace = WorkspaceStore(makeChatRuntime: { runtime })
        workspace.nativeCompositionIsClear = { true }
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        workspace.selectChat(threadID: seeded.id)
        let parentID = workspace.layout.focusedPaneID
        try await eventually { workspace.canOpenSideChat(from: parentID) }
        let opening = try XCTUnwrap(workspace.openSideChat(from: parentID))
        await opening.value
        let pane = try XCTUnwrap(workspace.sideChat?.pane)
        pane.draft = "Fixture cleanup intent"
        XCTAssertTrue(pane.send())
        await fulfillment(of: [probe.started], timeout: 2)

        let quit = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertTrue(quit.freeze())
        let settledOnFirstTry = await quit.drain()
        XCTAssertFalse(settledOnFirstTry)
        XCTAssertTrue(probe.cancellationRequested)
        XCTAssertTrue(workspace.sideChat?.pane === pane)
        XCTAssertEqual(probe.acknowledgmentCount, 0)
        XCTAssertNotNil(workspace.nativeQuitRefusalReason)
        quit.cancel()

        let closing = try XCTUnwrap(workspace.closeSideChat())
        await closing.value
        XCTAssertNil(workspace.sideChat)
        XCTAssertFalse(workspace.canOpenSideChat(from: parentID))
        XCTAssertNil(workspace.openSideChat(from: parentID))
        probe.setCleanupState(.settled)
        try await eventually { workspace.canOpenSideChat(from: parentID) }
        XCTAssertEqual(probe.acknowledgmentCount, 1)

        let retry = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertTrue(retry.freeze())
        let settledOnRetry = await retry.drain()
        XCTAssertTrue(settledOnRetry)
        retry.cancel()
    }

    private struct ProfileEntry: Equatable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    private func profileTree(_ root: URL) throws -> [String: ProfileEntry] {
        let urls = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var result: [String: ProfileEntry] = [:]
        for url in [root] + urls.compactMap({ $0 as? URL }) {
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0, "Fixture profile entry disappeared")
            result[String(url.path.dropFirst(root.path.count))] = ProfileEntry(inode: UInt64(info.st_ino), size: info.st_size,
                modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
        }
        return result
    }

    func testCreateCompleteReopenAndPaneHydration() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let profile = FolderProfile(fixture.owner)
        let threadID: UUID
        do {
            let service = fixture.service(profile: profile)
            await service.load()
            XCTAssertTrue(service.usesFolderStorage)
            let created = try await service.createThread()
            threadID = created.id
            let run = NativeChatRunOwner(paneID: UUID(), threadID: threadID,
                selectionGeneration: 1, requestID: UUID().uuidString)
            try service.reserveRun(run)
            let (started, _) = try await service.beginExecution(prompt: "Question before restart",
                userMessageID: UUID(), assistantMessageID: UUID(), provider: .developerDefault, owner: run)
            XCTAssertEqual(started.messages.last?.content, "Question before restart")
            let completed = try await service.completeExecution(text: "Answer after save",
                finishReason: "stop", usage: nil, owner: run)
            service.releaseRun(run)
            XCTAssertEqual(completed.messages.map(\.content), ["Question before restart", "Answer after save"])
        }

        let reopened = fixture.service(profile: profile)
        await reopened.load()
        XCTAssertEqual(reopened.thread(id: threadID)?.messages.count, 0, "Reopen should keep unopened chats cold")
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: FolderRuntime(),
            provider: .developerDefault, library: reopened, initialSelection: .restored(threadID))
        pane.draft = "Next question"
        try await eventually { pane.canSend }
        XCTAssertEqual(pane.messages.map(\.content), ["Question before restart", "Answer after save"])
        XCTAssertEqual(reopened.thread(id: threadID)?.executions.last?.status, .complete)
        XCTAssertFalse(pane.hasEarlierArchiveHistory)
        await pane.retire().value
    }

    func testRetryEarlierPagedReplyKeepsTheSameChatAndTheOlderAnswer() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let messages = try (0..<72).map { index in
            try NativeChatMessageRecord(role: index.isMultiple(of: 2) ? .user : .assistant,
                content: "Historical message \(index)", createdAt: Date(timeIntervalSince1970: Double(index + 2)))
        }
        let original = try await writer.create(metadata: .init(ownerID: fixture.owner,
            createdAtMilliseconds: 1_000), initialRecords: messages.map {
                .init(messages: [$0], updatedAtMilliseconds: $0.createdAtMilliseconds)
            })
        let capture = try await writer.captureContext(threadID: original.metadata.id,
            expectedRevision: original.metadata.revision, maximumMessages: 3, maximumUTF8Bytes: 16_384)
        _ = try await writer.commitContext(capture: capture, summary: "Summary includes the retried prompt",
            createdAtMilliseconds: 100_000)

        let service = fixture.service(profile: FolderProfile(fixture.owner))
        await service.load()
        let model = NativeModelConfiguration(provider: .developerDefault,
            contextCapacity: .init(limit: 16_384, provenance: .manual))
        let runtime = AutomaticMemoryRuntime { _ in
            AutomaticMemoryRunProbe(events: [.completed(text: "Retried answer", finishReason: "stop", usage: nil)])
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: model.provider,
            configuration: { model }, library: service, initialSelection: .restored(original.metadata.id))
        try await eventually { pane.canRetryLastResponse && pane.hasEarlierArchiveHistory }
        let reply = messages[3]
        XCTAssertFalse(pane.offersRetry(replyID: reply.id))
        for _ in 0..<4 where !pane.offersRetry(replyID: reply.id) {
            XCTAssertTrue(pane.canLoadEarlierArchiveHistory)
            pane.loadEarlierArchiveHistory()
            try await eventually { !pane.isLoadingEarlierArchiveHistory }
        }
        XCTAssertTrue(pane.offersRetry(replyID: reply.id))
        pane.requestRetry(replyID: reply.id, threadID: original.metadata.id,
            generation: pane.selectionGeneration)
        try await eventually { runtime.preparations.contains { $0.request.inferenceProfile == nil } && !pane.isRunning }
        await pane.drain().value
        XCTAssertNil(pane.errorMessage)
        XCTAssertEqual(service.threads.map(\.id), [original.metadata.id])
        XCTAssertEqual(pane.selectedThreadID, original.metadata.id)

        let sent = try XCTUnwrap(runtime.preparations.first { $0.request.inferenceProfile == nil }?.request)
        XCTAssertEqual(sent.provider, model.provider)
        XCTAssertEqual(sent.prompt, messages[2].content)
        XCTAssertTrue(sent.history.contains { $0.content.contains("Historical message 71") })
        let stored = try await writer.snapshot(threadID: original.metadata.id)
        let storedMessages = stored.page.records.reversed().flatMap(\.messages)
        XCTAssertEqual(stored.metadata.messageCount, original.metadata.messageCount + 2)
        XCTAssertEqual(storedMessages.suffix(2).first?.previousAttemptMessageID, messages[2].id)
        XCTAssertEqual(storedMessages.last?.content, "Retried answer")
        XCTAssertEqual(stored.metadata.lineage, original.metadata.lineage)
        XCTAssertTrue(pane.transcriptItems.contains { item in
            if case .previousAttempts(_, let attempts) = item {
                return attempts.contains { $0.text == reply.content }
            }
            return false
        })
        XCTAssertTrue(pane.transcriptItems.contains { item in
            if case .message(let message, _) = item { return message.id == messages.last?.id }
            return false
        })
        await pane.retire().value
    }

    func testLargeChatsReopenPageSearchAndEditAnOlderTurn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let smaller = try await seed(store: store, owner: fixture.owner, count: 2_000)
        let larger = try await seed(store: store, owner: fixture.owner, count: 10_000)
        let service = fixture.service(profile: FolderProfile(fixture.owner))
        await service.load()
        XCTAssertEqual(service.recentThreads.count, 2)
        XCTAssertTrue(service.recentThreads.allSatisfy { $0.messages.isEmpty })

        for seeded in [smaller, larger] {
            try await service.hydrateFolderThread(seeded.id)
            let tail = try XCTUnwrap(service.thread(id: seeded.id))
            XCTAssertEqual(tail.messages.count, 64)
            XCTAssertTrue(service.hasEarlierArchivedHistory(threadID: seeded.id))
            let found = try await service.archivedHistoryContains(threadID: seeded.id,
                query: seeded.oldest)
            let absent = try await service.archivedHistoryContains(threadID: seeded.id,
                query: "missing-\(seeded.id.uuidString)")
            XCTAssertTrue(found)
            XCTAssertFalse(absent)
            var cursor: NativeChatLogicalHistoryPageCursor?
            var messageCount = 0
            var uniqueIDs = Set<UUID>()
            repeat {
                let page = try await service.readOnlyArchivePage(threadID: seeded.id, before: cursor)
                messageCount += page.chunk.messages.count
                for message in page.chunk.messages {
                    XCTAssertTrue(uniqueIDs.insert(message.id).inserted)
                }
                cursor = page.earlier
            } while cursor != nil
            XCTAssertEqual(messageCount, seeded.count)
            XCTAssertEqual(uniqueIDs.count, seeded.count)
        }

        let pane = NativeChatPaneStore(paneID: UUID(), runtime: FolderRuntime(),
            provider: .developerDefault, library: service, initialSelection: .restored(larger.id))
        pane.draft = "Continue"
        try await eventually { pane.canSend && pane.canLoadEarlierArchiveHistory }
        pane.loadEarlierArchiveHistory()
        try await eventually { !pane.isLoadingEarlierArchiveHistory && pane.transcriptItems.count > 64 }
        XCTAssertEqual(pane.messages.count, 64, "Paged rows must remain presentation only")
        XCTAssertNil(pane.archiveHistoryErrorMessage, "Paging current folder history must succeed")
        await pane.retire().value

        let confirmation = try await service.captureArchiveBranchConfirmation(
            threadID: smaller.id, messageID: smaller.historicalUserID, kind: .edit)
        let branch = try await service.commitBranch(confirmation, editedPrompt: "Corrected historical prompt")
        try await service.hydrateFolderThread(branch.thread.id)
        let branchTail = try XCTUnwrap(service.thread(id: branch.thread.id))
        XCTAssertEqual(branchTail.messages.last?.content, "Corrected historical prompt")
        XCTAssertEqual(branchTail.lineage?.parentThreadID, smaller.id)
        XCTAssertEqual(branchTail.lineage?.parentMessageID, smaller.historicalUserID)
        XCTAssertEqual(service.thread(id: smaller.id)?.messages.count, 64,
            "Branching must preserve the source chat")
    }

    func testTwentyIndependentThousandMessageChatsReopenWithoutALibraryBudget() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let start = ContinuousClock.now
        for _ in 0..<20 { _ = try await seed(store: writer, owner: fixture.owner, count: 1_000) }
        let reader = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let heads = try await reader.list()
        XCTAssertEqual(heads.count, 20)
        XCTAssertEqual(heads.reduce(0) { $0 + $1.messageCount }, 20_000)
        print("Folder fixture: 20 × 1,000 create and reopen in \(start.duration(to: .now)).")
    }

    func testTenThousandMessageExportPreservesOrderRedactsAndRefusesStaleReview() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let history = try await seed(store: store, owner: fixture.owner, count: 10_000)
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        try await library.hydrateFolderThread(history.id)
        let revision = try XCTUnwrap(library.thread(id: history.id)).revision
        _ = try await library.rename(threadID: history.id, expectedRevision: revision,
            title: "Synthetic export user@example.test")
        let review = try await NativeChatFolderExport.capture(in: library, threadID: history.id)
        XCTAssertEqual(review.count, 10_000)
        XCTAssertEqual(review.sample.count, 3)
        XCTAssertEqual(review.title, "Synthetic export [email omitted]")
        let url = fixture.root.appendingPathComponent("export.json")
        let start = ContinuousClock.now
        try await review.save(in: library, to: url, markdown: false)
        let duration = start.duration(to: .now)
        let contents = try Data(contentsOf: url)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: contents) as? [String: Any])
        let rows = try XCTUnwrap(decoded["messages"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 10_000)
        XCTAssertEqual(rows.first?["text"] as? String, history.oldest)
        XCTAssertEqual(rows.last?["text"] as? String, "folder-10000-4999-answer")
        XCTAssertFalse(String(decoding: contents, as: UTF8.self).contains("user@example.test"))
        XCTAssertGreaterThan(contents.count, 512_000)
        print("Folder fixture: reviewed 10,000-message JSON export in \(duration), \(contents.count) bytes.")

        let selectedIDs = try Set([rows[0], rows[9_999]].map { row in
            try XCTUnwrap((row["id"] as? String).flatMap(UUID.init(uuidString:)))
        })
        let partial = try await NativeChatFolderExport.capture(in: library, threadID: history.id,
            selected: selectedIDs)
        XCTAssertEqual(partial.count, 2)
        XCTAssertEqual(partial.sourceCount, 10_000)
        let partialURL = fixture.root.appendingPathComponent("selection.json")
        try await partial.save(in: library, to: partialURL, markdown: false)
        let selection = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: partialURL))
            as? [String: Any])
        let selectedRows = try XCTUnwrap(selection["messages"] as? [[String: Any]])
        XCTAssertEqual(selectedRows.compactMap { $0["text"] as? String },
            [history.oldest, "folder-10000-4999-answer"])

        let renamedRevision = try XCTUnwrap(library.thread(id: history.id)).revision
        _ = try await library.rename(threadID: history.id, expectedRevision: renamedRevision, title: "Changed")
        do {
            try await review.save(in: library, to: url, markdown: true)
            XCTFail("Stale export review replaced the destination")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryServiceError, .staleSelection)
        }
        XCTAssertEqual(try Data(contentsOf: url), contents)
    }

    func testLargeChatsSendThroughFakeRuntimeAndKeepManualCompactionAfterReopen() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let threads = [try await seed(store: writer, owner: fixture.owner, count: 2_000),
                       try await seed(store: writer, owner: fixture.owner, count: 10_000)]
        let model = NativeModelConfiguration(provider: .developerDefault,
            contextCapacity: .init(limit: 16_384, provenance: .manual))
        for thread in threads {
            do {
                let service = fixture.service(profile: FolderProfile(fixture.owner))
                await service.load()
                let runtime = AutomaticMemoryRuntime { request in
                    AutomaticMemoryRunProbe(events: [.completed(
                        text: request.inferenceProfile == .contextSummary ? "Synthetic summary" : "Synthetic answer",
                        finishReason: "stop", usage: nil)])
                }
                let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: model.provider,
                    configuration: { model }, library: service, initialSelection: .restored(thread.id))
                pane.draft = "Synthetic follow-up"
                try await eventually { pane.canSend }
                XCTAssertTrue(pane.compactNow())
                await pane.drain().value
                XCTAssertNil(pane.errorMessage)
                XCTAssertEqual(service.folderRollingCheckpoints[thread.id]?.summary, "Synthetic summary")
                XCTAssertEqual(pane.draft, "Synthetic follow-up")
                let start = ContinuousClock.now
                XCTAssertTrue(pane.send())
                try await eventually { !pane.isRunning && service.canStartRun(threadID: thread.id) }
                let settled = await service.drain(threadID: thread.id)
                XCTAssertTrue(settled)
                await pane.drain().value
                XCTAssertNil(pane.errorMessage)
                XCTAssertEqual(pane.messages.suffix(2).map(\.content), ["Synthetic follow-up", "Synthetic answer"])
                XCTAssertEqual(runtime.preparations.filter { $0.request.inferenceProfile != .contextSummary }.count, 1)
                print("Folder fixture: \(thread.count) messages, fake send completed in \(start.duration(to: .now)).")
                await pane.retire().value
            }
            let reopened = fixture.service(profile: FolderProfile(fixture.owner))
            await reopened.load()
            try await reopened.hydrateFolderThread(thread.id)
            XCTAssertEqual(reopened.folderRollingCheckpoints[thread.id]?.summary, "Synthetic summary")
            XCTAssertEqual(reopened.thread(id: thread.id)?.messages.last?.content, "Synthetic answer")
        }
    }

    func test74VLongLocalBranchPreviewsCompactionAndSendsOneFittingTurn() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let source = try await seed(store: writer, owner: fixture.owner, count: 4)
        let service = fixture.service(profile: FolderProfile(fixture.owner))
        await service.load()
        try await service.hydrateFolderThread(source.id)
        let provider = NativeLocalModelProvider(kind: .llamacpp, providerId: "llamacpp",
            modelId: "fixture-local", baseUrl: "http://127.0.0.1:31031/v1")
        let model = NativeModelConfiguration(provider: provider,
            contextCapacity: .init(limit: 8_192, provenance: .manual))
        let unfinished = String(repeating: "Synthetic context. ", count: 2_000)
        let runtime = AutomaticMemoryRuntime { request in
            if request.prompt == "Stream an unfinished synthetic reply" {
                return AutomaticMemoryRunProbe(events: [.delta(unfinished)])
            }
            return AutomaticMemoryRunProbe(events: [.completed(
                text: request.inferenceProfile == .contextSummary ? "Synthetic summary" : "Synthetic answer",
                finishReason: "stop", usage: nil)])
        }
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(service)
        workspace.selectChat(threadID: source.id)
        let paneID = workspace.layout.focusedPaneID
        let sourcePane = try XCTUnwrap(workspace.chatStore(for: paneID))
        let targetID = try XCTUnwrap(service.thread(id: source.id)?.messages.last?.id)
        workspace.branchFromMessage(paneID: paneID, threadID: source.id,
            selectionGeneration: sourcePane.selectionGeneration, messageID: targetID)
        try await eventually { sourcePane.selectedThreadID != source.id && sourcePane.selectedThreadID != nil }
        let branchID = try XCTUnwrap(sourcePane.selectedThreadID)
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: { model }, library: service, initialSelection: .restored(branchID))
        pane.draft = "Stream an unfinished synthetic reply"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        try await eventually { !pane.isRunning && service.canStartRun(threadID: branchID) }
        let unfinishedThread = try XCTUnwrap(service.thread(id: branchID))
        XCTAssertEqual(unfinishedThread.executions.last?.status, .error)
        XCTAssertEqual(unfinishedThread.responseStates.last?.content, unfinished.trimmingCharacters(in: .whitespacesAndNewlines))
        let preview = await pane.composerHistoryPreview()
        XCTAssertEqual(preview?.requiresPreparation, true, "Over-budget history is eligible for compaction")

        pane.draft = "Continue the synthetic branch"
        XCTAssertTrue(pane.send())
        try await eventually { !pane.isRunning && service.canStartRun(threadID: branchID) }
        XCTAssertNil(pane.errorMessage)
        let turns = runtime.preparations.map(\.request).filter {
            $0.inferenceProfile != .contextSummary && $0.prompt != "Stream an unfinished synthetic reply"
        }
        XCTAssertEqual(turns.count, 1)
        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turn.prompt, "Continue the synthetic branch")
        let policy = try XCTUnwrap(turn.contextPolicy)
        let bytes = turn.history.reduce(turn.prompt.utf8.count) { $0 + $1.content.utf8.count }
        XCTAssertLessThanOrEqual((bytes + 3) / 4, policy.capacityTokens - policy.outputReserveTokens)
        XCTAssertEqual(service.folderRollingCheckpoints[branchID]?.summary, "Synthetic summary")
        XCTAssertEqual(pane.messages.last?.content, "Synthetic answer")
        await pane.retire().value
    }

    func test77A2CompactsFortyToolResultsAndKeepsOriginalChat() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let service = fixture.service(profile: FolderProfile(fixture.owner))
        await service.load()
        let thread = try await service.createThread()
        let provider = NativeLocalModelProvider(kind: .litellm, providerId: "litellm",
            modelId: "fixture", baseUrl: "http://127.0.0.1:31031/v1")
        let configuration = NativeModelConfiguration(provider: provider,
            contextCapacity: .init(limit: 16_384, provenance: .manual))
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: UUID().uuidString.lowercased())
        try service.reserveRun(owner)
        _ = try await service.beginExecution(prompt: "Read the synthetic files", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: provider, owner: owner)
        let repeatedOutput = String(repeating: "synthetic-long-file-content ", count: 400)
        for index in 0..<40 {
            let id = UUID().uuidString.lowercased()
            _ = try await service.beginToolCall(owner: owner, callID: id, toolName: "readFile",
                relativePath: "fixture-\(index).txt")
            let outcome = try NativeChatToolOutcome(status: .completed,
                observedAtMilliseconds: NativeChatMessageRecord.milliseconds(Date()),
                output: .init(observedUTF8: "Fixture \(index)\n" + repeatedOutput))
            _ = try await service.recordToolOutcome(owner: owner, callID: id, outcome: outcome)
            _ = try await service.resolveToolDelivery(owner: owner, callID: id, delivery: .delivered)
        }
        _ = try service.admitResponseDelta("Preserved unfinished reply", owner: owner)
        let original = try await service.terminalizeExecution(owner: owner, status: .error)
        service.releaseRun(owner)
        XCTAssertTrue(ChatCompactionEligibility.hasContent(thread: original, checkpointMessageID: nil))

        let runtime = AutomaticMemoryRuntime { request in
            let text = request.inferenceProfile == .contextSummary ? "Forty synthetic files were read." : "Continued in this chat."
            return AutomaticMemoryRunProbe(events: [.completed(text: text, finishReason: "stop", usage: nil)])
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: { configuration }, library: service, initialSelection: .restored(thread.id))
        pane.draft = "Continue the review"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        try await eventually { !pane.isRunning && service.canStartRun(threadID: thread.id) }
        XCTAssertNil(pane.errorMessage)
        XCTAssertEqual(pane.selectedThreadID, thread.id)
        XCTAssertEqual(pane.messages.first?.content, "Read the synthetic files")
        XCTAssertEqual(pane.messages.last?.content, "Continued in this chat.")
        let saved = try XCTUnwrap(service.thread(id: thread.id))
        XCTAssertEqual(saved.responseStates.first?.content, original.responseStates.first?.content)
        XCTAssertEqual(saved.toolHistory, original.toolHistory)
        let prepared = runtime.preparations.map(\.request)
        let summaries = prepared.filter { $0.inferenceProfile == .contextSummary }
        XCTAssertFalse(summaries.isEmpty)
        XCTAssertTrue(summaries.flatMap(\.history).contains { $0.content.contains("fixture-39.txt") })
        let longExcerpt = String(repeatedOutput.prefix(1_024))
        XCTAssertFalse(summaries.flatMap(\.history).contains { $0.content.contains(longExcerpt) })
        XCTAssertEqual(prepared.filter { $0.inferenceProfile == nil }.map(\.prompt), ["Continue the review"])
        await pane.retire().value
    }

    func test77A2OversizedNewestMessageKeepsDraftInTheSameChat() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let service = fixture.service(profile: FolderProfile(fixture.owner))
        await service.load()
        let thread = try await service.createThread()
        let provider = NativeLocalModelProvider(kind: .litellm, providerId: "litellm",
            modelId: "fixture", baseUrl: "http://127.0.0.1:31031/v1")
        let configuration = NativeModelConfiguration(provider: provider,
            contextCapacity: .init(limit: 8_192, provenance: .manual))
        let runtime = AutomaticMemoryRuntime { _ in
            XCTFail("An oversized message must never reach the runtime")
            return AutomaticMemoryRunProbe(events: [])
        }
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: { configuration }, library: service, initialSelection: .restored(thread.id))
        let draft = String(repeating: "Synthetic ", count: 4_000)
        pane.draft = draft
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        try await eventually { !pane.isRunning }
        XCTAssertEqual(pane.selectedThreadID, thread.id)
        XCTAssertEqual(pane.draft, draft)
        XCTAssertTrue(pane.errorMessage?.contains("This message alone exceeds the model’s input budget.") == true,
                      pane.errorMessage ?? "Missing failure")
        XCTAssertTrue(runtime.preparations.isEmpty)
        await pane.retire().value
    }

    func testLongBranchedChatFailureAndSecondSendStayGatedUntilExplicitCompactAndContinue() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.trashItem(at: fixture.root, resultingItemURL: nil) }
        let writer = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let source = try await seed(store: writer, owner: fixture.owner, count: 4)
        let service = fixture.service(profile: FolderProfile(fixture.owner))
        await service.load()
        try await service.hydrateFolderThread(source.id)
        let provider = NativeLocalModelProvider(kind: .llamacpp, providerId: "llamacpp",
            modelId: "fixture-local", baseUrl: "http://127.0.0.1:31031/v1")
        let model = NativeModelConfiguration(provider: provider,
            contextCapacity: .init(limit: 8_192, provenance: .manual))
        let unfinished = String(repeating: "Synthetic context. ", count: 2_000)
        let heldSummary = AutomaticMemoryRunProbe(events: [.completed(text: "Held memory", finishReason: "stop", usage: nil)],
            holdEvents: true)
        let sequence = BranchCompactionSummarySequence()
        let runtime = AutomaticMemoryRuntime { request in
            if request.prompt == "Stream an unfinished synthetic reply" {
                return AutomaticMemoryRunProbe(events: [.delta(unfinished)])
            }
            if request.inferenceProfile == .contextSummary {
                switch sequence.next() {
                case 1: return AutomaticMemoryRunProbe(events: [.completed(text: "", finishReason: "length", usage: nil)])
                case 2: return heldSummary
                default: return AutomaticMemoryRunProbe(events: [.completed(text: "Verified branch memory", finishReason: "stop", usage: nil)])
                }
            }
            return AutomaticMemoryRunProbe(events: [.completed(text: "One continued answer", finishReason: "stop", usage: nil)])
        }
        let workspace = WorkspaceStore(makeChatRuntime: { NonDispatchingFolderRuntime() })
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(service)
        workspace.selectChat(threadID: source.id)
        let paneID = workspace.layout.focusedPaneID
        let sourcePane = try XCTUnwrap(workspace.chatStore(for: paneID))
        let sourceRecord = try XCTUnwrap(service.thread(id: source.id))
        let targetID = try XCTUnwrap(sourceRecord.messages.last?.id)
        workspace.branchFromMessage(paneID: paneID, threadID: source.id,
            selectionGeneration: sourcePane.selectionGeneration, messageID: targetID)
        try await eventually { sourcePane.selectedThreadID != source.id && sourcePane.selectedThreadID != nil }
        let branchID = try XCTUnwrap(sourcePane.selectedThreadID)
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: provider,
            configuration: { model }, library: service, initialSelection: .restored(branchID))
        pane.draft = "Stream an unfinished synthetic reply"
        try await eventually { pane.canSend }
        XCTAssertTrue(pane.send())
        try await eventually { !pane.isRunning && service.canStartRun(threadID: branchID) }
        let before = try XCTUnwrap(service.thread(id: branchID))
        XCTAssertEqual(before.responseStates.last?.content, unfinished.trimmingCharacters(in: .whitespacesAndNewlines))
        let preview = await pane.composerHistoryPreview()
        XCTAssertEqual(preview?.requiresPreparation, true)
        let queuedPrompt = "Continue this exact branch after compacting"
        pane.draft = queuedPrompt

        XCTAssertTrue(pane.send())
        try await eventually { !pane.isRunning && service.canStartRun(threadID: branchID) }
        XCTAssertNotNil(pane.errorMessage)
        XCTAssertEqual(pane.draft, queuedPrompt)
        XCTAssertNil(service.folderRollingCheckpoints[branchID])
        XCTAssertEqual(service.thread(id: branchID), before, "A failed summary cannot append the queued turn")

        XCTAssertTrue(pane.send(), "A second Send must re-enter context preparation")
        await fulfillment(of: [heldSummary.started], timeout: 3)
        XCTAssertEqual(pane.compactionStatus, .compacting)
        XCTAssertFalse(pane.send(), "A held preparation owns send admission")
        XCTAssertFalse(pane.compactAndContinue { XCTFail("A duplicate action cannot queue another continuation") })
        XCTAssertEqual(service.thread(id: branchID), before)
        XCTAssertEqual(runtime.preparations.filter {
            $0.request.inferenceProfile != .contextSummary && $0.request.prompt != "Stream an unfinished synthetic reply"
        }.count, 0, "Neither the failed nor the second Send may bypass preparation")
        pane.cancel()
        heldSummary.releaseEvents()
        await pane.drain().value
        try await eventually { !pane.isRunning && service.canStartRun(threadID: branchID) }
        XCTAssertEqual(pane.draft, queuedPrompt)

        var continuations = 0
        XCTAssertTrue(pane.compactAndContinue {
            continuations += 1
            XCTAssertNotNil(service.folderRollingCheckpoints[branchID])
            XCTAssertEqual(pane.draft, queuedPrompt)
            XCTAssertTrue(pane.send(), "Explicit continuation re-enters ordinary send admission")
        })
        try await eventually { continuations == 1 && !pane.isRunning && service.canStartRun(threadID: branchID) }
        XCTAssertNil(pane.errorMessage)
        let turns = runtime.preparations.map(\.request).filter {
            $0.inferenceProfile != .contextSummary && $0.prompt != "Stream an unfinished synthetic reply"
        }
        XCTAssertEqual(turns.count, 1)
        let turn = try XCTUnwrap(turns.first)
        XCTAssertEqual(turn.prompt, queuedPrompt)
        let policy = try XCTUnwrap(turn.contextPolicy)
        let bytes = turn.history.reduce(turn.prompt.utf8.count) { $0 + $1.content.utf8.count }
        XCTAssertLessThanOrEqual((bytes + 3) / 4, policy.capacityTokens - policy.outputReserveTokens)
        XCTAssertEqual(pane.messages.last?.content, "One continued answer")
        XCTAssertEqual(service.thread(id: source.id), sourceRecord, "Compaction of a branch preserves its source")
        await pane.retire().value
    }

    func testInterruptedAppendAndDeleteInAnOwnedProcess() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let writer = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let created = try await writer.create(metadata: .init(ownerID: fixture.owner,
            createdAtMilliseconds: 1))
        let seed = CrashSeed(owner: fixture.owner, threadID: created.metadata.id,
            transaction: try crashTransaction(), revision: created.metadata.revision)
        try await runCrashChild("append", fixture: fixture, seed: seed)
        let reopened = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let replay = try await reopened.append(threadID: seed.threadID,
            transaction: seed.transaction, expectedRevision: seed.revision)
        XCTAssertEqual(replay.metadata.messageCount, 1)
        XCTAssertEqual(replay.page.records.map(\.id), [seed.transaction.id])
        try await runCrashChild("delete", fixture: fixture, seed: CrashSeed(owner: seed.owner,
            threadID: seed.threadID, transaction: seed.transaction, revision: replay.metadata.revision))
        let final = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let list = try await final.list()
        XCTAssertTrue(list.isEmpty)
        let trash = fixture.root.appendingPathComponent("chats-v2/.trash")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: trash.path).isEmpty)
    }

    func testToolReviewAndCheckpointsPersistPastTheTransactionPageBoundary() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let threadID: UUID
        do {
            let library = fixture.service(profile: FolderProfile(fixture.owner))
            await library.load()
            let thread = try await library.createThread()
            threadID = thread.id
            let owner = NativeChatRunOwner(paneID: UUID(), threadID: threadID,
                selectionGeneration: 1, requestID: UUID().uuidString.lowercased())
            try library.reserveRun(owner)
            _ = try await library.beginExecution(prompt: "Synthetic fixture", userMessageID: UUID(),
                assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
            let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(),
                grantID: UUID().uuidString.lowercased(), toolName: "createFile",
                arguments: .init(path: "fixture.txt", text: "synthetic"))
            _ = try library.admitResponseDelta("Preserved partial answer", owner: owner)
            _ = try await library.beginToolCall(owner: owner, callID: call.callID, toolName: call.toolName,
                relativePath: call.arguments.path)
            let request = NativeChatToolReviewRequest(id: UUID(), selection: .init(
                requestID: UUID(), windowID: UUID(), profileID: fixture.owner, grantID: ProjectGrantID(),
                grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data("fixture root".utf8)),
                displayName: "Fixture", persistence: .sessionOnly), sessionEpoch: UUID(),
                action: try .init(toolName: call.toolName, relativePath: call.arguments.path,
                    proposedContent: .init(observedUTF8: "synthetic")),
                approvalMode: .askForApproval, reason: .approvalMode)
            let review = try await library.prepareToolReview(owner: owner, call: call, request: request)
            try await library.resolveToolReview(owner: owner, review: review, disposition: .declined)
            do {
                try await library.resolveToolReview(owner: owner, review: review, disposition: .acceptedForThisAttempt)
                XCTFail("A settled review cannot become an authorization")
            } catch {}
            let observedAt = try NativeChatMessageRecord.milliseconds(Date())
            let refused = try await library.recordToolOutcome(owner: owner, callID: call.callID,
                outcome: .init(status: .failed, observedAtMilliseconds: observedAt))
            XCTAssertEqual(refused.outcome?.status, .denied)
            _ = try await library.resolveToolDelivery(owner: owner, callID: call.callID, delivery: .delivered)
            for _ in 0..<13 {
                let id = UUID().uuidString.lowercased()
                _ = try await library.beginToolCall(owner: owner, callID: id, toolName: "browser_snapshot")
                _ = try await library.recordToolOutcome(owner: owner, callID: id,
                    outcome: .init(status: .completed,
                        observedAtMilliseconds: NativeChatMessageRecord.milliseconds(Date()),
                        output: .init(browserObservedUTF8: "Synthetic browser receipt")))
                _ = try await library.resolveToolDelivery(owner: owner, callID: id, delivery: .delivered)
            }
            let ended = try await library.terminalizeExecution(owner: owner, status: .cancelled)
            XCTAssertEqual(ended.responseStates.last?.content, "Preserved partial answer")
            XCTAssertEqual(ended.toolHistory?.records.count, 14)
            library.releaseRun(owner)
        }
        let reopened = fixture.service(profile: FolderProfile(fixture.owner))
        await reopened.load()
        try await reopened.hydrateFolderThread(threadID)
        let saved = try XCTUnwrap(reopened.thread(id: threadID))
        XCTAssertEqual(saved.executions.last?.status, .cancelled)
        XCTAssertEqual(saved.responseStates.last?.content, "Preserved partial answer")
        XCTAssertEqual(saved.toolHistory?.records.first?.review?.disposition, .declined)
        XCTAssertEqual(saved.toolHistory?.records.count, 14)
        XCTAssertTrue(reopened.canStartRun(threadID: threadID))
    }

    func testRejectedToolReceiptDoesNotBlockTerminalization() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.service(profile: FolderProfile(fixture.owner))
        await library.load()
        let thread = try await library.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: UUID().uuidString.lowercased())
        try library.reserveRun(owner)
        _ = try await library.beginExecution(prompt: "Synthetic fixture", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: owner)
        let cap = NativeChatBrowserToolHistory.maximumOutputBytesPerExecution
        let size = NativeChatBrowserToolHistory.maximumOutputBytes
        let output = try NativeChatToolOutput(browserObservedUTF8: String(repeating: "a", count: size))
        for index in 0...(cap / size) {
            let id = UUID().uuidString.lowercased()
            if index < cap / size {
                _ = try await library.beginToolCall(owner: owner, callID: id, toolName: "browser_snapshot")
                let observed = try NativeChatToolOutcome(status: .completed,
                    observedAtMilliseconds: NativeChatMessageRecord.milliseconds(Date()), output: output)
                _ = try await library.recordToolOutcome(owner: owner, callID: id, outcome: observed)
            } else {
                do {
                    _ = try await library.beginToolCall(owner: owner, callID: id, toolName: "browser_snapshot")
                    XCTFail("The aggregate receipt limit was exceeded")
                } catch {
                    XCTAssertEqual(error as? NativeChatLibraryError, .invalidExecution)
                }
            }
        }
        let ended = try await library.terminalizeExecution(owner: owner, status: .error, failureCode: .storageFailure)
        XCTAssertEqual(ended.executions.last?.failureCode, .storageFailure)
        library.releaseRun(owner)
        XCTAssertTrue(library.canStartRun(threadID: thread.id))
    }

    private struct CrashSeed: Codable {
        let owner: LocalProfileID
        let threadID: UUID
        let transaction: NativeChatFolderTransaction
        let revision: UInt64
    }

    private func crashTransaction() throws -> NativeChatFolderTransaction {
        .init(messages: [try .init(id: UUID(), role: .user, content: "Crash fixture",
                                  createdAtMilliseconds: 2)], updatedAtMilliseconds: 2)
    }

    private func runCrashChild(_ role: String, fixture: Fixture, seed: CrashSeed) async throws {
        let request = fixture.root.appendingPathComponent("crash-fixture.json")
        try JSONEncoder().encode(seed).write(to: request, options: .atomic)
        let output = fixture.root.appendingPathComponent("child-\(role).log")
        XCTAssertTrue(FileManager.default.createFile(atPath: output.path, contents: nil))
        let log = try FileHandle(forWritingTo: output)
        defer { try? log.close() }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var executable = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&executable, &size) == 0 else { throw POSIXError(.ENOENT) }
        let path = executable.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let status = try await runArchiveEvidenceChild(executable: path,
            arguments: ["-XCTest", "NativeChatFolderServiceTests/testFolderCrashWorker",
                        Bundle(for: Self.self).bundleURL.path],
            environment: ["PATH": "/usr/bin:/bin", "FUSION_FOLDER_CRASH_OP": role,
                          "FUSION_FOLDER_CRASH_ROOT": fixture.root.path],
            log: log, timeout: 25)
        let receipt = fixture.root.appendingPathComponent("crash-\(role).hit")
        guard status != 0, (try? Data(contentsOf: receipt)) == Data(role.utf8) else {
            XCTFail("Owned fixture child missed \(role) checkpoint (wait status \(status)): "
                + (try String(contentsOf: output, encoding: .utf8)))
            return
        }
        print("Owned XCTest child terminated at \(role) checkpoint with wait status \(status).")
    }

    func testFolderCrashWorker() async throws {
        guard let role = ProcessInfo.processInfo.environment["FUSION_FOLDER_CRASH_OP"],
              let root = ProcessInfo.processInfo.environment["FUSION_FOLDER_CRASH_ROOT"] else { return }
        let folder = URL(fileURLWithPath: root, isDirectory: true)
        guard folder.deletingLastPathComponent().path == "/private/tmp",
              folder.lastPathComponent.hasPrefix("fusion-folder-service-"),
              ["append", "delete"].contains(role) else { throw NativeChatLibraryError.unsafeStorage }
        let seed = try JSONDecoder().decode(CrashSeed.self,
            from: Data(contentsOf: folder.appendingPathComponent("crash-fixture.json")))
        let store = NativeChatFolderStore(rootURL: folder, ownerID: seed.owner) { phase in
            switch (role, phase) {
            case ("append", .logSynced), ("delete", .deletionRenamed):
                try Data(role.utf8).write(to: folder.appendingPathComponent("crash-\(role).hit"), options: .atomic)
                _ = Darwin.kill(Darwin.getpid(), SIGKILL)
                Darwin._exit(2)
            default: break
            }
        }
        if role == "append" {
            _ = try await store.append(threadID: seed.threadID, transaction: seed.transaction,
                expectedRevision: seed.revision)
        } else {
            try await store.delete(threadID: seed.threadID, expectedRevision: seed.revision)
        }
        XCTFail("Owned fixture missed the requested crash point")
    }

    private struct Seeded {
        let id: UUID
        let count: Int
        let oldest: String
        let historicalUserID: UUID
    }

    private func seed(store: NativeChatFolderStore, owner: LocalProfileID,
                      count: Int) async throws -> Seeded {
        let id = UUID()
        let oldest = "folder-\(count)-0-user"
        var historicalUserID = UUID()
        var records: [NativeChatFolderTransaction] = []
        records.reserveCapacity(count / 2)
        for index in 0..<(count / 2) {
            let date = Date(timeIntervalSince1970: Double(index + 2))
            let user = try NativeChatMessageRecord(role: .user,
                content: "folder-\(count)-\(index)-user", createdAt: date)
            let assistant = try NativeChatMessageRecord(role: .assistant,
                content: "folder-\(count)-\(index)-answer", createdAt: date)
            if index == 200 { historicalUserID = user.id }
            records.append(.init(messages: [user, assistant],
                updatedAtMilliseconds: Int64(index + 2) * 1_000))
        }
        _ = try await store.create(metadata: .init(ownerID: owner, id: id,
            title: "Folder \(count)", createdAtMilliseconds: 1_000), initialRecords: records)
        return .init(id: id, count: count, oldest: oldest, historicalUserID: historicalUserID)
    }

    private func eventually(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("Folder pane did not hydrate"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor private final class NotificationRouteWindow: NSWindow {
    private(set) var frontRequests = 0
    override func makeKeyAndOrderFront(_ sender: Any?) { frontRequests += 1 }
}

private final class BranchCompactionSummarySequence: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

private struct Fixture {
    let root: URL
    let owner = LocalProfileID()

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-folder-service-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
    }

    @MainActor func service(profile: FolderProfile) -> NativeChatLibraryService {
        NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor FolderProfile: NativeDeviceProfileProviding {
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

private struct FolderRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func cancel(requestID: String) async {}
}


private struct NonDispatchingFolderRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("A manual branch must not start a model request")
        return AsyncThrowingStream { $0.finish() }
    }

    func cancel(requestID: String) async {}
}
