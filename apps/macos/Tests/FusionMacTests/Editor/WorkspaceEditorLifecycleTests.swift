import FusionCore
import Observation
import XCTest
@testable import FusionMac

/// Supplied bytes/headless native sessions only. No real app, picker or grant.
@MainActor
final class WorkspaceEditorLifecycleTests: XCTestCase {
    func testNewFileRoutesToExactDuplicateCodePaneAndRequestsEditorFocus() throws {
        let (workspace, originalPane, originalBuffer) = try editable()
        workspace.nativeCloseIsProtected = { true }
        workspace.add(.code)
        let duplicate = workspace.layout.focusedPaneID
        workspace.createNewFile(paneID: duplicate)
        let draft = try XCTUnwrap(workspace.projects?.editors.pane(paneID: duplicate)?.selectedBuffer)
        XCTAssertNil(draft.document.source)
        XCTAssertEqual(workspace.keyboardFocusRequest?.paneID, duplicate)
        XCTAssertTrue(workspace.projects?.editors.pane(paneID: originalPane)?.selectedBuffer === originalBuffer)
        workspace.createNewFile(paneID: UUID())
        XCTAssertEqual(workspace.projects?.editors.pane(paneID: duplicate)?.buffers.count, 1)
        try draft.session.replaceText("retain this draft")
        workspace.requestTabClose(paneID: duplicate, bufferID: draft.id)
        XCTAssertNotNil(workspace.pendingChange)
        workspace.createNewFile(paneID: duplicate)
        XCTAssertEqual(workspace.projects?.editors.pane(paneID: duplicate)?.buffers.count, 1)
    }

    func testNewFileCreatesCodePaneWithoutProjectSelectionAndRequiresCloseProtection() throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        XCTAssertFalse(workspace.canCreateNewFile)
        workspace.nativeCloseIsProtected = { true }
        XCTAssertTrue(workspace.canCreateNewFile)
        workspace.createNewFile()
        let pane = workspace.layout.focusedPaneID
        XCTAssertEqual(workspace.layout.panes.first(where: { $0.id == pane })?.kind, .code)
        XCTAssertNotNil(workspace.projects?.editors.pane(paneID: pane)?.selectedBuffer)
        XCTAssertNil(workspace.projects?.selection)
    }
    func testNewFileAndLayoutAvailabilityRejectsBlockedComposition() throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        XCTAssertTrue(workspace.canCreateNewFile)
        XCTAssertTrue(workspace.canRequestLayoutPreset)

        let original = workspace.layout
        workspace.nativeCompositionIsClear = { false }
        XCTAssertFalse(workspace.canCreateNewFile)
        XCTAssertFalse(workspace.canRequestLayoutPreset)
        workspace.createNewFile()
        workspace.requestPreset(.code)
        XCTAssertEqual(workspace.layout, original)

        workspace.nativeCompositionIsClear = { true }
        XCTAssertTrue(workspace.canCreateNewFile)
        XCTAssertTrue(workspace.canRequestLayoutPreset)
        workspace.createNewFile()
        let focused = workspace.layout.focusedPaneID
        XCTAssertEqual(workspace.layout.panes.first(where: { $0.id == focused })?.kind, .code)
        XCTAssertNotNil(workspace.projects?.editors.pane(paneID: focused)?.selectedBuffer)
    }

    func testNewerDraftAndEditUndoABARejectOldDiscard() throws {
        for undo in [false, true] {
            let workspace = WorkspaceStore(); workspace.requestPreset(.twoChats)
            let pane = workspace.layout.panes[0].id
            workspace.drafts[pane] = "first"
            workspace.requestClose(pane)
            let intent = try XCTUnwrap(workspace.pendingChange)
            workspace.drafts[pane] = "second"
            if undo { workspace.drafts[pane] = "first" }
            workspace.confirmPendingChange(id: intent.id)
            XCTAssertEqual(workspace.layout.panes.count, 2)
            XCTAssertEqual(workspace.drafts[pane], undo ? "first" : "second")
            XCTAssertNotNil(workspace.errorMessage)
        }
    }

    func testCanonicalEquivalentDraftBytesAreDistinctRevisions() throws {
        let workspace = WorkspaceStore(); workspace.requestPreset(.twoChats)
        let pane = workspace.layout.panes[0].id
        workspace.drafts[pane] = "e\u{301}"
        workspace.requestClose(pane)
        let intent = try XCTUnwrap(workspace.pendingChange)
        workspace.drafts[pane] = "é"
        workspace.confirmPendingChange(id: intent.id)
        XCTAssertEqual(workspace.layout.panes.count, 2)
        XCTAssertEqual(Data(try XCTUnwrap(workspace.drafts[pane]).utf8), Data("é".utf8))
    }

    func testOldCancelOrConfirmCannotReplaceNewDialogAndWhitespaceIsWork() throws {
        let workspace = WorkspaceStore(); workspace.requestPreset(.twoChats)
        let pane = workspace.layout.panes[0].id
        workspace.drafts[pane] = " \n"
        workspace.requestClose(pane)
        let first = try XCTUnwrap(workspace.pendingChange)
        workspace.cancelPendingChange(id: first.id)
        workspace.requestClose(pane)
        let second = try XCTUnwrap(workspace.pendingChange)
        workspace.cancelPendingChange(id: first.id)
        workspace.confirmPendingChange(id: first.id)
        XCTAssertEqual(workspace.pendingChange?.id, second.id)
        XCTAssertEqual(workspace.layout.panes.count, 2)
    }

    func testDirtyPaneCloseCancelRetainsExactSessionAndUndo() throws {
        let (workspace, pane, buffer) = try editable()
        try buffer.session.replaceText("new text")
        workspace.requestClose(pane)
        let intent = try XCTUnwrap(workspace.pendingChange)
        workspace.cancelPendingChange(id: intent.id)
        XCTAssertTrue(workspace.projects?.editors.pane(paneID: pane)?.selectedBuffer === buffer)
        XCTAssertEqual(buffer.document.text, "new text")
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "baseline")
    }

    func testDirtyTabNewRevisionRejectsOldConfirmation() throws {
        let (workspace, pane, buffer) = try editable()
        try buffer.session.replaceText("first edit")
        workspace.requestTabClose(paneID: pane, bufferID: buffer.id)
        let intent = try XCTUnwrap(workspace.pendingChange)
        try buffer.session.replaceText("newer edit")
        workspace.confirmPendingChange(id: intent.id)
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(buffer.document.text, "newer edit")
        XCTAssertEqual(workspace.projects?.editors.pane(paneID: pane)?.buffers.count, 1)
    }

    func testConfirmedTabCloseDoesNotDisposeSibling() throws {
        let (workspace, pane, buffer) = try editable()
        let sibling = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document(), displayName: "second.txt", paneID: pane)
        try buffer.session.replaceText("discard me")
        try sibling.session.replaceText("keep me")
        workspace.requestTabClose(paneID: pane, bufferID: buffer.id)
        workspace.confirmPendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        XCTAssertTrue(buffer.session.isClosed)
        XCTAssertFalse(sibling.session.isClosed)
        XCTAssertEqual(sibling.document.text, "keep me")
        XCTAssertEqual(workspace.projects?.editors.pane(paneID: pane)?.buffers.map(\.id), [sibling.id])
    }

    func testPresetProtectsAllCopiesAndDraftsWithoutPartialDiscard() throws {
        let (workspace, pane, buffer) = try editable()
        let chat = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.drafts[chat] = "unsent"
        try buffer.session.replaceText("first edit")
        workspace.requestPreset(.browser)
        let intent = try XCTUnwrap(workspace.pendingChange)
        workspace.drafts[chat] = "newer unsent"
        workspace.confirmPendingChange(id: intent.id)
        XCTAssertTrue(workspace.layout.panes.contains(where: { $0.id == pane }))
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(workspace.drafts[chat], "newer unsent")
    }

    func testDetachedSourceInvalidatesPendingDiscardAndPreservesCopy() throws {
        let (workspace, pane, buffer) = try editable()
        try buffer.session.replaceText("keep")
        workspace.requestClose(pane)
        let intent = try XCTUnwrap(workspace.pendingChange)
        workspace.projects?.editors.detachSources()
        workspace.confirmPendingChange(id: intent.id)
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(buffer.document.text, "keep")
    }

    func testCleanSiblingBecomingDirtyInvalidatesWholePaneDiscard() throws {
        let (workspace, pane, buffer) = try editable()
        let sibling = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document(), displayName: "sibling.txt", paneID: pane)
        try buffer.session.replaceText("old dirty")
        workspace.requestClose(pane)
        let intent = try XCTUnwrap(workspace.pendingChange)
        try sibling.session.replaceText("new dirty")
        workspace.confirmPendingChange(id: intent.id)
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertFalse(sibling.session.isClosed)
    }

    func testNativeWindowCloseRequiresExactRetryAndDisposesOnlyOnWillClose() async throws {
        let (workspace, _, buffer) = try editable()
        try buffer.session.replaceText("unsaved")
        var retryAccepted = false
        XCTAssertFalse(workspace.requestNativeWindowClose {
            retryAccepted = workspace.requestNativeWindowClose(retry: {})
        })
        let intent = try XCTUnwrap(workspace.pendingChange)
        XCTAssertFalse(buffer.session.isClosed)
        workspace.confirmPendingChange(id: intent.id)
        XCTAssertTrue(retryAccepted)
        XCTAssertTrue(workspace.isInputFrozen)
        XCTAssertFalse(buffer.session.isClosed)
        let closeTask = workspace.finishNativeClose()
        XCTAssertFalse(buffer.session.isClosed)
        _ = await closeTask?.value
        XCTAssertTrue(buffer.session.isClosed)
        XCTAssertTrue(workspace.isClosed)
    }

    func testOriginalDelegateVetoDoesNotLeaveFrozenOrBlanketApprovedWindow() throws {
        let (workspace, _, buffer) = try editable()
        try buffer.session.replaceText("unsaved")
        var retried = false
        XCTAssertFalse(workspace.requestNativeWindowClose { retried = true })
        workspace.confirmPendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
        XCTAssertTrue(retried)
        XCTAssertFalse(workspace.isInputFrozen)
        try buffer.session.replaceText("still editable")
        XCTAssertFalse(workspace.requestNativeWindowClose(retry: {}))
        XCTAssertNotNil(workspace.pendingChange)
    }

    func testMarkedChatOrNativeTextBlocksCloseBeforePreparation() throws {
        let (workspace, pane, buffer) = try editable()
        workspace.nativeCompositionIsClear = { false }
        workspace.requestClose(pane)
        workspace.requestTabClose(paneID: pane, bufferID: buffer.id)
        XCTAssertNil(workspace.pendingChange)
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertFalse(workspace.requestNativeWindowClose(retry: {}))
        XCTAssertNil(workspace.prepareForNativeQuit())
    }

    func testQuitFreezeRejectsDraftAndNativeMutationThenCancelRestoresUndo() async throws {
        let (workspace, _, buffer) = try editable()
        let chat = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.drafts[chat] = "retained draft"
        try buffer.session.replaceText("retained edit")
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertTrue(preparation.hasUnsavedChanges)
        XCTAssertTrue(preparation.freeze())
        XCTAssertTrue(preparation.isCurrent(), "The controlled source detach must use a new frozen receipt")
        let before = workspace.layout
        workspace.drafts[chat] = "must not replace"
        workspace.add(.chat); workspace.requestPreset(.browser); workspace.openProject()
        XCTAssertEqual(workspace.drafts[chat], "retained draft")
        XCTAssertEqual(workspace.layout, before)
        XCTAssertThrowsError(try buffer.session.replaceText("must not edit"))
        XCTAssertFalse(buffer.session.undo())
        let drained = await preparation.drain()
        XCTAssertTrue(drained)
        XCTAssertTrue(preparation.isCurrent())
        preparation.cancel()
        XCTAssertFalse(workspace.isInputFrozen)
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertEqual(workspace.projects?.phase, .idle)
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "baseline")
        workspace.drafts[chat] = "editable again"
        XCTAssertEqual(workspace.drafts[chat], "editable again")
    }

    func testQuitRejectsNewEditsMadeDuringReviewWithoutDisposingAnything() throws {
        let (workspace, _, buffer) = try editable()
        try buffer.session.replaceText("first")
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        try buffer.session.replaceText("newer")
        XCTAssertFalse(preparation.isCurrent())
        XCTAssertFalse(preparation.freeze())
        preparation.cancel()
        XCTAssertEqual(buffer.document.text, "newer")
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertFalse(workspace.hasPendingConfirmation)
    }

    func testQuitFreezeCannotAdoptAnUnreviewedEditFromSynchronousObservation() throws {
        let (workspace, pane, first) = try editable()
        let second = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document(), displayName: "second.txt", paneID: pane)
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        withObservationTracking { _ = first.session.isEditingSuspended } onChange: {
            MainActor.assumeIsolated { try? second.session.replaceText("unreviewed edit") }
        }
        XCTAssertFalse(preparation.freeze())
        XCTAssertFalse(preparation.isCurrent())
        preparation.cancel()
        XCTAssertEqual(second.document.text, "unreviewed edit")
        XCTAssertFalse(first.session.isClosed); XCTAssertFalse(second.session.isClosed)
        XCTAssertFalse(workspace.isInputFrozen)
        XCTAssertEqual(workspace.projects?.phase, .idle)
        XCTAssertTrue(second.session.undo())
    }

    func testNativeWindowFreezeRejectsNewObservationEditsForCleanAndConfirmedClose() throws {
        for initiallyDirty in [false, true] {
            let (workspace, pane, first) = try editable()
            let second = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document(), displayName: "second.txt", paneID: pane)
            if initiallyDirty { try first.session.replaceText("reviewed edit") }
            withObservationTracking { _ = first.session.isEditingSuspended } onChange: {
                MainActor.assumeIsolated { try? second.session.replaceText("newer unreviewed edit") }
            }
            var retryAccepted = false
            XCTAssertFalse(workspace.requestNativeWindowClose {
                retryAccepted = workspace.requestNativeWindowClose(retry: {})
            })
            if initiallyDirty {
                workspace.confirmPendingChange(id: try XCTUnwrap(workspace.pendingChange?.id))
            }
            XCTAssertFalse(retryAccepted)
            XCTAssertFalse(workspace.isInputFrozen)
            XCTAssertFalse(first.session.isClosed); XCTAssertFalse(second.session.isClosed)
            XCTAssertEqual(second.document.text, "newer unreviewed edit")
            XCTAssertTrue(second.session.undo())
            // A rejected freeze must not leave an old blanket close permit.
            try second.session.replaceText("still needs a fresh decision")
            XCTAssertFalse(workspace.requestNativeWindowClose(retry: {}))
            XCTAssertNotNil(workspace.pendingChange)
        }
    }

    func testPendingSheetPreventsQuitFromStackingAnotherDecision() throws {
        let (workspace, pane, buffer) = try editable()
        try buffer.session.replaceText("keep")
        workspace.requestClose(pane)
        let id = try XCTUnwrap(workspace.pendingChange?.id)
        XCTAssertNil(workspace.prepareForNativeQuit())
        XCTAssertEqual(workspace.pendingChange?.id, id)
    }

    func testCloseTabCommandUsesKeyboardControlOwnerAcrossDuplicateCodePanes() throws {
        let (workspace, firstPane, first) = try editable()
        workspace.add(.code)
        let secondPane = workspace.layout.focusedPaneID
        let second = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document(), displayName: "second.txt", paneID: secondPane)
        workspace.focus(firstPane)
        // The tab/Files/Find FocusState callback records the control's pane,
        // without forcing native editor focus away from that control.
        workspace.recordKeyboardFocus(secondPane)
        XCTAssertEqual(workspace.layout.focusedPaneID, firstPane, "A hidden control callback must not reveal its old pane")
        workspace.selectWorkTab(id: secondPane)
        workspace.recordKeyboardFocus(secondPane)
        XCTAssertTrue(workspace.canCloseFocusedTab)
        workspace.requestFocusedTabClose()
        XCTAssertTrue(second.session.isClosed)
        XCTAssertFalse(first.session.isClosed)
        XCTAssertEqual(workspace.layout.focusedPaneID, secondPane)
        XCTAssertFalse(workspace.canCloseFocusedTab)
    }

    func testTabCloseButtonRecordsItsExactPaneBeforeRequestingConfirmation() throws {
        let (workspace, firstPane, first) = try editable()
        workspace.add(.code)
        let other = workspace.layout.focusedPaneID
        try first.session.replaceText("unsaved")
        XCTAssertNotEqual(firstPane, other)
        workspace.requestTabClose(paneID: firstPane, bufferID: first.id)
        XCTAssertNil(workspace.pendingChange, "A hidden file-tab callback must not open a review")
        workspace.selectWorkTab(id: firstPane)
        workspace.requestTabClose(paneID: firstPane, bufferID: first.id)
        XCTAssertEqual(workspace.layout.focusedPaneID, firstPane)
        XCTAssertNotNil(workspace.pendingChange)
        workspace.cancelPendingChange()
        XCTAssertFalse(first.session.isClosed)
    }

    func testPresetCommitHoldsDraftInputThroughEditorFreezeAndLayoutPublication() throws {
        let (workspace, _, buffer) = try editable()
        let chat = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.drafts[chat] = "approved draft"
        try buffer.session.replaceText("approved edit")
        workspace.requestPreset(.browser)
        let intent = try XCTUnwrap(workspace.pendingChange)
        var draftDuringFreeze: String?
        withObservationTracking { _ = buffer.session.isEditingSuspended } onChange: {
            MainActor.assumeIsolated {
                workspace.drafts[chat] = "must not be admitted during commit"
                draftDuringFreeze = workspace.drafts[chat]
            }
        }
        withObservationTracking { _ = workspace.layout } onChange: {
            MainActor.assumeIsolated { workspace.drafts[chat] = "must not resurrect during layout publication" }
        }
        workspace.confirmPendingChange(id: intent.id)
        XCTAssertEqual(draftDuringFreeze, "approved draft")
        XCTAssertTrue(buffer.session.isClosed)
        XCTAssertNil(workspace.drafts[chat])
        XCTAssertEqual(workspace.layout.panes.map(\.kind), [.browser])
        XCTAssertFalse(workspace.isInputFrozen)
        XCTAssertFalse(workspace.hasPendingConfirmation)
    }

    func testPresetWholeSnapshotRecheckRetainsDraftIfLaterEditorChangesWhileFreezing() throws {
        let (workspace, pane, first) = try editable()
        let second = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document(), displayName: "second.txt", paneID: pane)
        let chat = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.drafts[chat] = "keep my draft"
        try first.session.replaceText("reviewed edit")
        workspace.requestPreset(.browser)
        let intent = try XCTUnwrap(workspace.pendingChange)
        withObservationTracking { _ = first.session.isEditingSuspended } onChange: {
            MainActor.assumeIsolated { try? second.session.replaceText("newer edit") }
        }
        workspace.confirmPendingChange(id: intent.id)
        XCTAssertEqual(workspace.drafts[chat], "keep my draft")
        XCTAssertEqual(second.document.text, "newer edit")
        XCTAssertFalse(first.session.isClosed); XCTAssertFalse(second.session.isClosed)
        XCTAssertEqual(workspace.layout.panes.count, 2)
        XCTAssertFalse(workspace.isInputFrozen)
    }

    func testNewCodePresetReconcilesOwnerAfterThawSoCopyAdmissionWorks() throws {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.requestPreset(.chatCode)
        let pane = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let owner = try XCTUnwrap(workspace.projects?.editors.pane(paneID: pane))
        let buffer = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document(), displayName: "copy.txt", paneID: pane)
        XCTAssertTrue(owner.selectedBuffer === buffer)
        XCTAssertNil(workspace.errorMessage)
    }

    func testClosingOtherPaneKeepsExistingCodeOwnerWithoutPausedError() throws {
        let (workspace, code, buffer) = try editable()
        workspace.add(.chat)
        let extraChat = workspace.layout.focusedPaneID
        workspace.requestClose(extraChat)
        XCTAssertNil(workspace.errorMessage)
        XCTAssertTrue(workspace.projects?.editors.pane(paneID: code)?.selectedBuffer === buffer)
        XCTAssertFalse(buffer.session.isClosed)
    }

    func testFailedProfileRecoveryCanReviewQuitWithoutLosingItsGateOnCancel() throws {
        let (workspace, _, buffer) = try editable()
        let projects = try XCTUnwrap(workspace.projects), recovery = UUID()
        try buffer.session.replaceText("keep while profile is broken")
        projects.beginProfileRecovery(recoveryID: recovery)
        projects.failProfileRecovery(recovery)
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertTrue(preparation.hasUnsavedChanges)
        XCTAssertTrue(preparation.freeze()); XCTAssertTrue(preparation.isCurrent())
        preparation.cancel()
        XCTAssertEqual(projects.phase, .profileRecoveryFailed)
        XCTAssertFalse(projects.canChooseFolder)
        XCTAssertFalse(buffer.session.isClosed); XCTAssertTrue(buffer.session.undo())
        XCTAssertFalse(workspace.isInputFrozen)
        XCTAssertNotNil(workspace.prepareForNativeQuit(), "The failed gate must still permit a later explicit Quit review")
    }

    func testFailedProfileRecoveryCanDrainAcceptedQuitBeforeDisposingItsCopy() async throws {
        let (workspace, _, buffer) = try editable()
        let projects = try XCTUnwrap(workspace.projects), recovery = UUID()
        try buffer.session.replaceText("reviewed discard")
        projects.beginProfileRecovery(recoveryID: recovery)
        projects.failProfileRecovery(recovery)
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        XCTAssertTrue(preparation.freeze())
        let drained = await preparation.drain()
        XCTAssertTrue(drained); XCTAssertTrue(preparation.isCurrent())
        XCTAssertFalse(buffer.session.isClosed)
        preparation.finish()
        _ = await workspace.finishNativeClose()?.value
        XCTAssertTrue(buffer.session.isClosed); XCTAssertTrue(workspace.isClosed)
    }

    private func document() throws -> EditorDocument {
        EditorDocument(baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
    }
    private func editable() throws -> (WorkspaceStore, UUID, EditorBufferStore) {
        let workspace = WorkspaceStore()
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let pane = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
        let buffer = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document(), displayName: "sample.txt", paneID: pane)
        return (workspace, pane, buffer)
    }
}
