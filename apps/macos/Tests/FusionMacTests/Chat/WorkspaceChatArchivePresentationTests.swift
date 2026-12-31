import Foundation
import XCTest

/// Source-wiring checks while hosted window and keyboard control is held.
/// The workspace behavior is covered by NativeChatFolderServiceTests.
final class WorkspaceChatArchivePresentationTests: XCTestCase {
    func testArchivedComposerCannotOfferOrPickSlashAndProjectSuggestions() throws {
        let pane = try viewSource("ChatPaneView")
        let skills = try viewSource("Skills/NativeSkillComposer")
        let mention = try viewSource("NativeProjectMention")
        XCTAssertTrue(pane.contains("canPresent: !selectedChatIsArchived"))
        XCTAssertTrue(skills.contains("canPresent: Bool"))
        XCTAssertTrue(skills.contains("!input.isArchived"))
        XCTAssertTrue(mention.contains("workspace.chatLibrary?.archivedChatIDs.contains"))
        XCTAssertTrue(pane.contains(
            "FusionMotionPresence(isPresented: !selectedChatIsArchived(chat) && projectMention.isOpen)"
        ), "The animated mention list must still suppress archived chats")
    }

    func testBulkRenameIsNotOfferedAndClickAwayEndsInlineEditor() throws {
        let commands = try appSource("WorkspaceCommands")
        let chatMenu = try viewSource("WorkspaceChatControls")
        let sidebar = try viewSource("SidebarView")
        XCTAssertTrue(commands.contains("if workspace?.isSelectingChats != true"))
        XCTAssertTrue(chatMenu.contains("if !workspace.isSelectingChats"))
        XCTAssertTrue(sidebar.contains(".onChange(of: focusedChatRename)"))
    }

    func testArchiveOffersImmediateUndoAndOneRestoreInsteadOfComposerInput() throws {
        let sidebar = try viewSource("SidebarView")
        let list = try XCTUnwrap(sidebar.range(of: "chatList(rowUpdates.displayed)"))
        let rootBody = try XCTUnwrap(sidebar[..<list.lowerBound].range(of: "var body: some View {", options: .backwards))
        let beforeScroll = sidebar[rootBody.upperBound..<list.lowerBound]
        XCTAssertTrue(beforeScroll.contains("Text(\"Chat archived.\")"))
        XCTAssertTrue(beforeScroll.contains("Button(\"Undo\") { workspace.undoRecentlyArchivedChat(archive.id) }"))
        XCTAssertTrue(beforeScroll.contains("workspace.canUndoRecentlyArchivedChat"),
            "Undo sits above the scrolling list and is available for the exact saved archive revision")

        let composer = try viewSource("ChatPaneView")
        let archivedStart = try XCTUnwrap(composer.range(of:
            "if let threadID = chat.selectedThreadID, chats.archivedChatIDs.contains(threadID) {"))
        let archivedTail = composer[archivedStart.upperBound...]
        let nextComposerInput = try XCTUnwrap(archivedTail.range(of: "composerInput(chat)"))
        let restoreBranch = try XCTUnwrap(archivedTail.range(of: "} else {"))
        XCTAssertLessThan(restoreBranch.lowerBound, nextComposerInput.lowerBound,
            "The message box must be in the non-archived branch")
        let archivedControls = String(archivedTail[..<restoreBranch.lowerBound])
        XCTAssertTrue(archivedControls.contains("Button(\"Restore chat\")"))
        XCTAssertTrue(archivedControls.contains("workspace.setChatListFlag(.archived, value: false, threadID: threadID)"))
        XCTAssertEqual(archivedControls.components(separatedBy: "Button(").count - 1, 1,
            "The archived composer should offer one Restore action")
        XCTAssertFalse(archivedControls.contains("Text(\"Restore this chat to send new messages.\")"))
    }

    func testArchivedListHasVisibleBackAndRenameEditsInRowWithReturnAndEscape() throws {
        let sidebar = try viewSource("SidebarView")
        XCTAssertTrue(sidebar.contains("Button(\"Back\", systemImage: \"chevron.left\")"))
        XCTAssertTrue(sidebar.contains("workspace.toggleArchivedChats()"))
        XCTAssertTrue(sidebar.contains(".accessibilityIdentifier(\"sidebar.archived.back\")"))

        let row = try XCTUnwrap(sidebar.components(separatedBy: "private func chatRow(_ thread:").last?
            .components(separatedBy: "private var accountStatus:").first)
        XCTAssertTrue(row.contains("TextField(\"Chat title\", text: $workspace.chatRenameDraft)"))
        XCTAssertTrue(row.contains(".onSubmit { workspace.confirmChatRename(rename.id) }"))
        XCTAssertTrue(row.contains(".onExitCommand { workspace.cancelChatRename(rename.id) }"))
        XCTAssertTrue(row.contains(".sidebarReorderHandle(.chat(thread.id)"))
        XCTAssertTrue(row.contains("if double {"))
        XCTAssertTrue(row.contains("workspace.requestChatRename(threadID: thread.id)"))
        XCTAssertFalse(sidebar.contains(".alert(\"Rename Chat\""),
            "Rename should remain in its sidebar row")
    }

    func testExternalRenameRevealsSidebarProjectRowAndKeepsArchivedTrashMenu() throws {
        let root = try viewSource("WorkspaceRootView")
        let sidebar = try viewSource("SidebarView")
        XCTAssertTrue(root.contains(".onChange(of: workspace.pendingChatRename?.id)"))
        XCTAssertTrue(root.contains("if renameID != nil { sidebarRequestedVisibility = .all }"))
        XCTAssertTrue(root.contains("if visibility == .detailOnly, let rename = workspace.pendingChatRename"))
        XCTAssertTrue(sidebar.contains("collapsedProjects.remove(project.key)"))
        XCTAssertTrue(sidebar.contains("ObjectIdentifier(chats) == rename.libraryIdentity"))
        XCTAssertTrue(sidebar.contains("!rows.threads.contains(where: { $0.id == rename.threadID })"))
        XCTAssertFalse(sidebar.contains(".onDisappear { workspace.cancelChatRename(rename.id) }"),
            "A transient row move must not dismiss the new inline field")
        let archived = try XCTUnwrap(sidebar.components(separatedBy: "if rows.showsArchivedChats {").dropFirst().first?
            .components(separatedBy: "if rows.isSearching").first)
        XCTAssertTrue(archived.contains("if chats.usesFolderStorage { chatSectionActions }"),
            "The archived header must keep Local Chat Trash")
    }

    private func viewSource(_ name: String) throws -> String {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: mac.appendingPathComponent("Sources/FusionMac/Views/\(name).swift"),
                          encoding: .utf8)
    }

    private func appSource(_ name: String) throws -> String {
        let mac = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: mac.appendingPathComponent("Sources/FusionMac/App/\(name).swift"),
                          encoding: .utf8)
    }
}
