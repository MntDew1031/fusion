import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceWorkPanelRoutingTests: XCTestCase {
    func testHiddenTabsRetainSessionsDraftsAndUndoThroughRoleCollapseAndSelection() throws {
        let (store, first, buffer) = try editable()
        let main = store.layout.workPanel.primaryPaneID
        store.drafts[main] = "Unsent main chat"
        try buffer.session.replaceText("edited")
        store.add(.code); let second = store.layout.focusedPaneID
        let registry = store.layout.panes
        XCTAssertFalse(store.isPaneVisible(first)); XCTAssertTrue(store.isPaneVisible(second))
        let focus = store.keyboardFocusRequest
        store.recordKeyboardFocus(first)
        XCTAssertEqual(store.layout.focusedPaneID, second); XCTAssertEqual(store.keyboardFocusRequest, focus)
        store.setPanelCollapsed(true)
        XCTAssertEqual(store.layout.panes, registry); XCTAssertEqual(store.layout.focusedPaneID, main)
        store.selectWorkTab(id: first)
        XCTAssertTrue(store.isPaneVisible(first)); XCTAssertFalse(store.layout.workPanel.isPanelCollapsed)
        XCTAssertTrue(store.projects?.editors.pane(paneID: first)?.selectedBuffer === buffer)
        XCTAssertTrue(buffer.session.undo()); XCTAssertEqual(buffer.document.text, "baseline")
        store.usePaneAsPrimary(first)
        XCTAssertEqual(store.layout.panes, registry); XCTAssertEqual(store.layout.workPanel.primaryPaneID, first)
        XCTAssertEqual(store.drafts[main], "Unsent main chat")
    }

    func testCompactGeometryDoesNotIssueFocusAndExplicitCommandsRevealOnlyTarget() throws {
        let (store, code, _) = try editable()
        let main = store.layout.workPanel.primaryPaneID
        let request = store.keyboardFocusRequest
        store.setWorkPanelCompactMode(true)
        XCTAssertEqual(store.keyboardFocusRequest, request)
        XCTAssertTrue(store.isPaneVisible(code)); XCTAssertFalse(store.isPaneVisible(main))
        store.focus(main)
        XCTAssertTrue(store.isPaneVisible(main)); XCTAssertFalse(store.isPaneVisible(code))
        store.recordKeyboardFocus(code)
        XCTAssertEqual(store.layout.focusedPaneID, main)
        store.focusNextPane()
        XCTAssertEqual(store.layout.focusedPaneID, code); XCTAssertTrue(store.isPaneVisible(code))
        store.setPanelCollapsed(true); store.selectNextWorkTab()
        XCTAssertEqual(store.layout.focusedPaneID, code); XCTAssertTrue(store.layout.isWorkPanelVisible)
    }

    func testCyclingWorkTabsUsesTheFocusedSplitTab() throws {
        let (store, code, _) = try editable()
        store.add(.chat)
        let split = store.layout.focusedPaneID
        store.toggleWorkbenchSplit(split)
        XCTAssertEqual(store.layout.splitPaneID, split)
        store.selectWorkTab(id: code)

        store.selectNextWorkTab()
        XCTAssertEqual(store.layout.focusedPaneID, split)
        XCTAssertEqual(store.layout.workPanel.selectedTabID, code)
        store.selectNextWorkTab()
        XCTAssertEqual(store.layout.focusedPaneID, code)
        store.selectPreviousWorkTab()
        XCTAssertEqual(store.layout.focusedPaneID, split)
        store.selectPreviousWorkTab()
        XCTAssertEqual(store.layout.focusedPaneID, code)
    }

    func testCompositionRefusesTabSwitchCollapseAddAndCompactHiding() throws {
        let (store, first, _) = try editable()
        store.add(.code); let second = store.layout.focusedPaneID
        let original = store.layout, request = store.keyboardFocusRequest
        store.nativeCompositionIsClear = { false }
        XCTAssertFalse(store.canInteractWithWorkPanel)
        XCTAssertFalse(store.canAddPane)
        store.selectWorkTab(id: first); store.setPanelCollapsed(true); store.add(.chat)
        store.setWorkPanelCompactMode(true); store.select(.memory)
        XCTAssertEqual(store.destination, .code)
        XCTAssertEqual(store.layout, original); XCTAssertEqual(store.keyboardFocusRequest, request)
        XCTAssertEqual(store.errorMessage, "Finish text composition before changing work tabs.")
        XCTAssertFalse(store.workPanelCompactMode); XCTAssertEqual(store.layout.focusedPaneID, second)
    }

    func testHiddenDirtyCloseReviewBlocksPresentationAndCancelPreservesExactOwner() throws {
        let (store, first, buffer) = try editable()
        try buffer.session.replaceText("keep or discard")
        store.add(.code); let second = store.layout.focusedPaneID
        store.requestClose(first)
        let confirmation = try XCTUnwrap(store.pendingChange)
        XCTAssertFalse(store.canChangeWorkPanelPresentation)
        store.setPanelCollapsed(true); store.selectWorkTab(id: first)
        XCTAssertEqual(store.layout.focusedPaneID, second)
        store.cancelPendingChange(id: confirmation.id)
        XCTAssertTrue(store.projects?.editors.pane(paneID: first)?.selectedBuffer === buffer)
        XCTAssertEqual(buffer.document.text, "keep or discard")
        store.requestClose(first)
        store.confirmPendingChange(id: try XCTUnwrap(store.pendingChange).id)
        XCTAssertTrue(buffer.session.isClosed)
        XCTAssertEqual(store.layout.focusedPaneID, second)
    }

    func testHiddenDirtyBufferParticipatesInPresetAndQuitReview() throws {
        let (store, code, buffer) = try editable()
        try buffer.session.replaceText("hidden unsaved work")
        store.add(.chat)
        XCTAssertFalse(store.isPaneVisible(code))
        store.requestPreset(.chat)
        XCTAssertTrue(try XCTUnwrap(store.pendingChange).snapshot.hasUnsavedChanges)
        store.cancelPendingChange()
        let quit = try XCTUnwrap(store.prepareForNativeQuit())
        XCTAssertTrue(quit.hasUnsavedChanges)
        quit.cancel()
        XCTAssertFalse(buffer.session.isClosed)
    }

    func testCommandsDoNotSaveOrFindCoveredWorkbenchAndNewFileRevealsExactCode() throws {
        let (store, code, buffer) = try editable()
        XCTAssertTrue(store.canSaveFocusedDocument)
        store.select(.memory)
        XCTAssertFalse(store.isPaneVisible(code)); XCTAssertFalse(store.canSaveFocusedDocument)
        XCTAssertFalse(store.canFindFocusedDocument)
        let count = try XCTUnwrap(store.projects?.editors.pane(paneID: code)).buffers.count
        store.createNewFile()
        XCTAssertTrue(store.isPaneVisible(code)); XCTAssertEqual(store.layout.focusedPaneID, code)
        XCTAssertEqual(store.projects?.editors.pane(paneID: code)?.buffers.count, count + 1)
        XCTAssertFalse(buffer.session.isClosed)
    }

    func testBranchReviewBlocksWorkPanelSelectionUntilExactReviewEnds() async throws {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: WorkPanelProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load(); _ = try await library.createThread()
        let store = WorkspaceStore(makeChatRuntime: { WorkPanelRuntime() })
        store.bindChatLibrary(library)
        let main = store.layout.workPanel.primaryPaneID
        store.add(.chat); let sideChat = store.layout.focusedPaneID
        let chat = try XCTUnwrap(store.chatStore(for: sideChat))
        chat.draft = "Fixture branch source"; XCTAssertTrue(chat.send())
        for _ in 0..<200 { if chat.state == .idle && !chat.messages.isEmpty { break }; try await Task.sleep(for: .milliseconds(5)) }
        store.add(.code); let code = store.layout.focusedPaneID
        store.selectWorkTab(id: sideChat); store.focus(main)
        XCTAssertTrue(store.isPaneVisible(sideChat))
        let confirmation = try XCTUnwrap(chat.makeEditConfirmation(messageID: try XCTUnwrap(chat.messages.first).id))
        XCTAssertFalse(store.canChangeWorkPanelPresentation)
        let registry = store.layout.panes
        store.selectWorkTab(id: code); store.setPanelCollapsed(true); store.setWorkPanelCompactMode(true)
        store.requestPreset(.chat); store.requestClose(sideChat)
        XCTAssertEqual(store.layout.panes, registry)
        XCTAssertEqual(store.layout.focusedPaneID, main); XCTAssertFalse(store.workPanelCompactMode)
        XCTAssertTrue(store.isPaneVisible(sideChat), "Compact geometry hid a visible branch-review owner")
        chat.cancelBranchConfirmation(confirmation)
        XCTAssertTrue(store.canChangeWorkPanelPresentation)
        store.selectWorkTab(id: code); XCTAssertEqual(store.layout.focusedPaneID, code)
    }

    private func editable() throws -> (WorkspaceStore, UUID, EditorBufferStore) {
        let store = WorkspaceStore(makeChatRuntime: { WorkPanelRuntime() })
        store.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        store.nativeCloseIsProtected = { true }
        store.add(.code); let code = store.layout.focusedPaneID
        let document = EditorDocument(baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
        let buffer = try XCTUnwrap(store.projects).editors.insertCopy(document: document, displayName: "fixture.txt", paneID: code)
        return (store, code, buffer)
    }
}

private actor WorkPanelProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try NativeChatMutationID(sequence: sequence)
    }
}
private actor WorkPanelRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.yield(.completed(text: "Fixture response", finishReason: "stop", usage: nil)); $0.finish() }
    }
    func cancel(requestID: String) {}
}
