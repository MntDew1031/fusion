import AppKit
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class EditorPaneStoreTests: XCTestCase {
    private var ownedPanes: [EditorPaneStore] = []

    func testUntitledDraftsHaveIndependentEmptyUTF8BaselinesAndCloseProtection() throws {
        let pane = makePane()
        let first = try pane.createUntitledDraft()
        let second = try pane.createUntitledDraft()
        XCTAssertEqual(first.displayName, "Untitled")
        XCTAssertEqual(second.displayName, "Untitled 2")
        XCTAssertNil(first.document.source)
        XCTAssertEqual(first.document.baseline.bytes, Data())
        XCTAssertEqual(first.document.text, "")
        XCTAssertFalse(first.isModified)
        XCTAssertTrue(pane.selectedBuffer === second)
        XCTAssertFalse(first.copyExport === second.copyExport)
        try first.session.replaceText("new file\n")
        XCTAssertTrue(first.isModified)
        guard case .confirmationRequired = try pane.requestClose(first.id) else {
            return XCTFail("A draft with text must require discard confirmation")
        }
        XCTAssertFalse(first.session.isClosed)
        XCTAssertEqual(second.document.text, "")
    }

    func testBrowserSnapshotIsDetachedEditableCopyWithoutSourceSaveAuthority() throws {
        let pane = makePane()
        var snapshot = "<main>Original page</main>"
        let buffer = try pane.insertBrowserSnapshot(text: snapshot)
        XCTAssertEqual(buffer.fileOrigin, .browserImport)
        XCTAssertNil(buffer.document.source)
        XCTAssertFalse(pane.isSourceSaveEligible(buffer.id))
        XCTAssertEqual(buffer.document.text, snapshot)

        snapshot = "<main>Later page</main>"
        XCTAssertEqual(buffer.document.text, "<main>Original page</main>")
        try buffer.session.replaceText("<main>Edited copy</main>")
        XCTAssertEqual(snapshot, "<main>Later page</main>")
        XCTAssertEqual(buffer.document.bytesForExportedCopy(), Data("<main>Edited copy</main>".utf8))
        XCTAssertFalse(pane.isSourceSaveEligible(buffer.id))
    }

    func testUntitledDraftUsesExistingBufferLimitAndSuspensionGate() throws {
        let pane = makePane()
        pane.suspendEditing(true)
        XCTAssertThrowsError(try pane.createUntitledDraft())
        pane.suspendEditing(false)
        for _ in 0..<EditorPaneStore.maximumBufferCount { _ = try pane.createUntitledDraft() }
        let selected = pane.selectedBufferID
        XCTAssertThrowsError(try pane.createUntitledDraft()) { error in
            XCTAssertEqual(error as? EditorPaneError, .bufferLimit)
        }
        XCTAssertEqual(pane.selectedBufferID, selected)
    }

    override func tearDown() {
        autoreleasepool {
            ownedPanes.forEach { $0.retireAfterWindowPreflight() }
            ownedPanes.removeAll()
        }
        super.tearDown()
    }

    func testCleanBufferWithMarkedTextCannotCloseOrRetire() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        let host = NativeEditorMountView()
        host.bind(opened.session)
        defer { host.unbind(); opened.session.dispose() }
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: 0, length: 4))
        XCTAssertTrue(text.hasMarkedText())
        XCTAssertFalse(opened.isModified, "Composition has not committed to the model yet")
        XCTAssertThrowsError(try pane.requestClose(opened.id)) { error in
            XCTAssertEqual(error as? EditorPaneError, .editingInProgress)
        }
        XCTAssertNil(pane.pendingClose)
        XCTAssertFalse(pane.retireIfUnmodified())
        XCTAssertFalse(opened.session.isClosed)
        text.unmarkText()
        XCTAssertTrue(opened.isModified)
        XCTAssertFalse(pane.retireIfUnmodified())
        let intent = try requestIntent(pane, opened)
        XCTAssertTrue(pane.confirmDiscard(intent.id))
    }

    func testCompositionStartedAfterDiscardPromptKeepsBufferOpen() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        try opened.session.replaceText("dirty")
        let intent = try requestIntent(pane, opened)
        let host = NativeEditorMountView()
        host.bind(opened.session)
        defer { host.unbind(); opened.session.dispose() }
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: 0, length: 5))
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertNil(pane.pendingClose)
        XCTAssertFalse(opened.session.isClosed)
        XCTAssertEqual(pane.errorMessage, EditorPaneError.editingInProgress.localizedDescription)
        text.unmarkText()
        XCTAssertEqual(opened.document.text, "仮")
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertEqual(pane.buffers.count, 1)
    }

    func testNativeEditsInvalidateObservedDirtyStateThroughBufferWrapper() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        let changed = EditorObservedFlag()
        withObservationTracking {
            _ = pane.selectedBuffer?.isModified
            _ = pane.hasModifiedBuffers
        } onChange: { changed.set() }
        try opened.session.replaceText("changed")
        XCTAssertTrue(changed.value)
        XCTAssertTrue(pane.selectedBuffer?.isModified == true)
        XCTAssertTrue(pane.hasModifiedBuffers)
    }

    func testTabsOwnIndependentSessionsAndSelection() async throws {
        let pane = makePane()
        let first = try pane.insert(document("first"), displayName: "first.swift")
        let second = try pane.insert(document("second"), displayName: "second.swift")
        XCTAssertEqual(pane.selectedBufferID, second.id)
        try pane.select(first.id)
        try first.session.replaceText("changed")
        XCTAssertEqual(first.document.text, "changed")
        XCTAssertEqual(second.document.text, "second")
        XCTAssertTrue(first.isModified)
        XCTAssertFalse(second.isModified)
        XCTAssertTrue(pane.selectedBuffer === first)
        XCTAssertFalse(first.session === second.session)
    }

    func testDuplicatePanesAndWindowsNeverShareBuffersForSameSuppliedBytes() async throws {
        let window = UUID()
        let panes = [makePane(window: window), makePane(window: window), makePane()]
        let opened = try panes.map { try $0.insert(document("same"), displayName: "same.swift") }
        XCTAssertEqual(Set(opened.map(\.id)).count, 3)
        try opened[0].session.replaceText("edited in first pane")
        XCTAssertEqual(opened.map { $0.document.text }, ["edited in first pane", "same", "same"])
        XCTAssertFalse(opened[0].session === opened[1].session)
    }

    func testReorderRetainsBufferSessionRevisionAndSelection() async throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one.swift")
        let second = try pane.insert(document("two"), displayName: "two.swift")
        try first.session.replaceText("edited")
        let revision = first.document.revision
        try pane.select(first.id)
        try pane.move(first.id, to: 1)
        XCTAssertEqual(pane.buffers.map(\.id), [second.id, first.id])
        XCTAssertTrue(pane.buffers[1] === first)
        XCTAssertEqual(first.document.revision, revision)
        XCTAssertEqual(pane.selectedBufferID, first.id)
    }

    func testCloseUnmodifiedTabDisposesOnlyItsSessionAndSelectsNeighbor() async throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one")
        let second = try pane.insert(document("two"), displayName: "two")
        let third = try pane.insert(document("three"), displayName: "three")
        try pane.select(second.id)
        XCTAssertEqual(try pane.requestClose(second.id), .closed)
        XCTAssertTrue(second.session.isClosed)
        XCTAssertFalse(first.session.isClosed)
        XCTAssertFalse(third.session.isClosed)
        XCTAssertEqual(pane.selectedBufferID, third.id)
        XCTAssertEqual(try pane.requestClose(third.id), .closed)
        XCTAssertEqual(pane.selectedBufferID, first.id)
        XCTAssertEqual(try pane.requestClose(first.id), .closed)
        XCTAssertNil(pane.selectedBufferID)
    }

    func testClosingBackgroundTabDoesNotMoveSelection() async throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one")
        let second = try pane.insert(document("two"), displayName: "two")
        XCTAssertEqual(try pane.requestClose(first.id), .closed)
        XCTAssertEqual(pane.selectedBufferID, second.id)
    }

    func testCleanCloseDisposesBeforeObservedRemovalAndRejectsReentrantMembershipChanges() throws {
        let pane = makePane()
        let target = try pane.insert(document("base"), displayName: "target")
        let sibling = try pane.insert(document("sibling"), displayName: "sibling")
        let replacement = document("reentrant")
        let changed = EditorObservedFlag()
        withObservationTracking { _ = pane.buffers } onChange: {
            MainActor.assumeIsolated {
                changed.set()
                XCTAssertTrue(target.session.isClosed)
                expectPaneMutationToThrow { try target.session.replaceText("newer") }
                expectPaneMutationToThrow { try pane.requestClose(sibling.id) }
                expectPaneMutationToThrow { try pane.insert(replacement, displayName: "new") }
                expectPaneMutationToThrow { try pane.move(sibling.id, to: 0) }
                XCTAssertFalse(pane.retireIfUnmodified())
            }
        }
        XCTAssertEqual(try pane.requestClose(target.id), .closed)
        XCTAssertTrue(changed.value)
        XCTAssertEqual(target.document.text, "base")
        XCTAssertEqual(target.document.revision, 1)
        XCTAssertEqual(pane.buffers.map(\.id), [sibling.id])
        XCTAssertFalse(sibling.session.isClosed)
    }

    func testConfirmedDirtyCloseDisposesBeforeObservedRemovalWithoutLosingNewerBytes() throws {
        let pane = makePane()
        let target = try pane.insert(document("base"), displayName: "target")
        try target.session.replaceText("reviewed edit")
        let intent = try requestIntent(pane, target)
        let before = target.document
        let changed = EditorObservedFlag()
        withObservationTracking { _ = pane.buffers } onChange: {
            MainActor.assumeIsolated {
                changed.set()
                target.session.suspendEditing(false)
                expectPaneMutationToThrow { try target.session.replaceText("unreviewed edit") }
                XCTAssertFalse(pane.confirmDiscard(intent.id))
            }
        }
        XCTAssertTrue(pane.confirmDiscard(intent.id))
        XCTAssertTrue(changed.value)
        XCTAssertEqual(target.document.text, before.text)
        XCTAssertEqual(target.document.revision, before.revision)
        XCTAssertTrue(target.session.isClosed)
        XCTAssertTrue(pane.buffers.isEmpty)
    }

    func testConfirmedCloseRejectsEditDuringIntentConsumptionWithoutDisposingTarget() throws {
        let pane = makePane()
        let target = try pane.insert(document("base"), displayName: "target")
        try target.session.replaceText("reviewed edit")
        let intent = try requestIntent(pane, target)
        withObservationTracking { _ = pane.pendingClose } onChange: {
            MainActor.assumeIsolated { try? target.session.replaceText("newer edit") }
        }
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertEqual(target.document.text, "newer edit")
        XCTAssertFalse(target.session.isClosed)
        XCTAssertFalse(target.session.isEditingSuspended)
        XCTAssertNil(pane.pendingClose)
    }

    func testDirectBufferDetachmentInvalidatesReceiptCapturedAtPromptCreation() throws {
        let pane = makePane()
        let target = try pane.insert(document("base"), displayName: "target")
        try target.session.replaceText("reviewed edit")
        let intent = try requestIntent(pane, target)
        let revision = target.document.revision
        target.detachSource()
        XCTAssertEqual(target.document.revision, revision)
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertFalse(target.session.isClosed)
        XCTAssertFalse(target.session.isEditingSuspended)
    }

    func testCleanCloseRechecksDetachmentAfterTargetFreezeAndBlocksAggregateReentry() throws {
        let owner = EditorWindowStore(windowID: UUID(), budget: ProjectResourceBudget())
        let paneID = UUID(), pane = try owner.ensurePane(paneID: paneID)
        own(pane)
        let target = try owner.insertCopy(document: document("base"), displayName: "target", paneID: paneID)
        withObservationTracking { _ = target.session.isEditingSuspended } onChange: {
            MainActor.assumeIsolated {
                target.detachSource()
                expectPaneMutationToThrow { try owner.snapshot(paneIDs: [paneID]) }
            }
        }
        XCTAssertThrowsError(try pane.requestClose(target.id)) {
            XCTAssertEqual($0 as? EditorPaneError, .changedSinceConfirmation)
        }
        XCTAssertFalse(target.session.isClosed)
        XCTAssertFalse(target.session.isEditingSuspended)
        XCTAssertEqual(pane.buffers.map(\.id), [target.id])
    }

    func testModifiedCloseRequiresExactConfirmationAndCancelPreservesText() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code.swift")
        try opened.session.replaceText("modified")
        let intent = try requestIntent(pane, opened)
        XCTAssertEqual(try pane.requestClose(opened.id), .confirmationRequired(intent.id))
        XCTAssertFalse(pane.cancelClose(UUID()))
        XCTAssertFalse(pane.confirmDiscard(UUID()))
        XCTAssertEqual(pane.pendingClose?.id, intent.id)
        XCTAssertTrue(pane.cancelClose(intent.id))
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertEqual(opened.document.text, "modified")
        XCTAssertFalse(opened.session.isClosed)
    }

    func testExactDiscardClosesOnceWithoutTouchingSibling() async throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one")
        let second = try pane.insert(document("two"), displayName: "two")
        try first.session.replaceText("dirty")
        let intent = try requestIntent(pane, first)
        XCTAssertTrue(pane.confirmDiscard(intent.id))
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertTrue(first.session.isClosed)
        XCTAssertEqual(pane.buffers.map(\.id), [second.id])
        XCTAssertEqual(second.document.text, "two")
    }

    func testEditAfterConfirmationCannotBeDiscardedByStaleAction() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        try opened.session.replaceText("first edit")
        let intent = try requestIntent(pane, opened)
        try opened.session.replaceText("newer edit")
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertNil(pane.pendingClose)
        XCTAssertEqual(opened.document.text, "newer edit")
        XCTAssertFalse(opened.session.isClosed)
        XCTAssertEqual(pane.errorMessage, EditorPaneError.changedSinceConfirmation.localizedDescription)
        let fresh = try requestIntent(pane, opened)
        XCTAssertTrue(pane.confirmDiscard(fresh.id))
    }

    func testEditThenReturnToSameTextStillInvalidatesOldConfirmation() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        try opened.session.replaceText("dirty")
        let intent = try requestIntent(pane, opened)
        try opened.session.replaceText("other")
        try opened.session.replaceText("dirty")
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertEqual(opened.document.text, "dirty")
        XCTAssertEqual(pane.buffers.count, 1)
    }

    func testNoOpEditKeepsExactConfirmationValid() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        try opened.session.replaceText("dirty")
        let intent = try requestIntent(pane, opened)
        try opened.session.replaceText("dirty")
        XCTAssertTrue(pane.confirmDiscard(intent.id))
    }

    func testPendingConfirmationIsNotReplacedByAnotherTabClose() async throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one")
        let second = try pane.insert(document("two"), displayName: "two")
        try first.session.replaceText("dirty")
        let intent = try requestIntent(pane, first)
        XCTAssertThrowsError(try pane.requestClose(second.id)) { error in
            XCTAssertEqual(error as? EditorPaneError, .confirmationPending)
        }
        XCTAssertEqual(pane.pendingClose?.id, intent.id)
        XCTAssertFalse(second.session.isClosed)
    }

    func testDetachRetainsModifiedAndCleanDocumentsAndInvalidatesOldIntent() async throws {
        let pane = makePane()
        let first = try pane.insert(document("base", source: source(pane)), displayName: "source.swift")
        let second = try pane.insert(document("clean", source: source(pane)), displayName: "other.swift")
        try first.session.replaceText("unsaved")
        let revision = first.document.revision
        let intent = try requestIntent(pane, first)
        pane.detachSources()
        XCTAssertFalse(pane.confirmDiscard(intent.id))
        XCTAssertEqual(first.sourceStatus, .detachedSnapshot)
        XCTAssertEqual(second.sourceStatus, .detachedSnapshot)
        XCTAssertEqual(first.document.text, "unsaved")
        XCTAssertEqual(first.document.revision, revision)
        XCTAssertEqual(second.document.text, "clean")
        XCTAssertFalse(first.session.isClosed)
        XCTAssertFalse(pane.retireIfUnmodified())
    }

    func testRetirementRefusesDirtyBuffersUntilExplicitDiscard() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        try opened.session.replaceText("dirty")
        XCTAssertFalse(pane.retireIfUnmodified())
        XCTAssertFalse(pane.isRetired)
        XCTAssertEqual(opened.document.text, "dirty")
        let intent = try requestIntent(pane, opened)
        XCTAssertFalse(pane.retireIfUnmodified())
        XCTAssertTrue(pane.confirmDiscard(intent.id))
        XCTAssertTrue(pane.retireIfUnmodified())
        XCTAssertTrue(pane.retireIfUnmodified())
        XCTAssertTrue(pane.isRetired)
    }

    func testRetirementOfCleanPaneIsTerminalAndRejectsLateInsertAndSelection() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        XCTAssertTrue(pane.retireIfUnmodified())
        XCTAssertTrue(opened.session.isClosed)
        XCTAssertNil(pane.selectedBufferID)
        XCTAssertThrowsError(try pane.insert(document("late"), displayName: "late")) { error in
            XCTAssertEqual(error as? EditorPaneError, .closed)
        }
        XCTAssertThrowsError(try pane.select(opened.id))
        XCTAssertThrowsError(try opened.session.replaceText("late edit"))
        XCTAssertEqual(opened.document.text, "base")
    }

    func testCleanRetirementRechecksWholeSetAfterLaterBufferEditDuringFreeze() throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one")
        let second = try pane.insert(document("two"), displayName: "two")
        withObservationTracking { _ = first.session.isEditingSuspended } onChange: {
            MainActor.assumeIsolated { try? second.session.replaceText("newer edit") }
        }
        XCTAssertFalse(pane.retireIfUnmodified())
        XCTAssertFalse(pane.isRetired)
        XCTAssertFalse(first.session.isClosed); XCTAssertFalse(second.session.isClosed)
        XCTAssertFalse(first.session.isEditingSuspended); XCTAssertFalse(second.session.isEditingSuspended)
        XCTAssertEqual(second.document.text, "newer edit")
        XCTAssertEqual(pane.buffers.map(\.id), [first.id, second.id])
    }

    func testCleanRetirementDisposesPayloadsBeforePublishingRetiredState() throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one")
        let second = try pane.insert(document("two"), displayName: "two")
        let changed = EditorObservedFlag()
        withObservationTracking { _ = pane.isRetired } onChange: {
            MainActor.assumeIsolated {
                changed.set()
                pane.suspendEditing(false)
                expectPaneMutationToThrow { try first.session.replaceText("late one") }
                expectPaneMutationToThrow { try second.session.replaceText("late two") }
                XCTAssertFalse(pane.retireIfUnmodified())
            }
        }
        XCTAssertTrue(pane.retireIfUnmodified())
        XCTAssertTrue(changed.value)
        XCTAssertEqual(first.document.text, "one"); XCTAssertEqual(second.document.text, "two")
        XCTAssertTrue(pane.isRetired); XCTAssertTrue(pane.buffers.isEmpty)
    }

    func testLanguageBindingWillChangeAppliesPaneHoldAndRejectsNewBuffer() throws {
        let pane = makePane()
        let existing = try pane.createUntitledDraft()
        pane.languageBindingsWillChange = { _ in
            pane.suspendEditing(true)
            pane.suspendEditing(false)
        }
        defer { pane.languageBindingsWillChange = { _ in } }
        XCTAssertThrowsError(try pane.createUntitledDraft())
        XCTAssertTrue(pane.isEditingSuspended)
        XCTAssertTrue(existing.session.isEditingSuspended)
        XCTAssertEqual(pane.buffers.count, 1)
        XCTAssertTrue(pane.selectedBuffer === existing)
        XCTAssertThrowsError(try existing.session.replaceText("held"))
    }

    func testLanguageBindingDidChangeAppliesPaneHoldToPublishedBuffer() throws {
        let pane = makePane()
        pane.languageBindingsDidChange = { _ in pane.suspendEditing(true) }
        defer { pane.languageBindingsDidChange = { _ in } }
        let opened = try pane.createUntitledDraft()
        XCTAssertTrue(pane.isEditingSuspended)
        XCTAssertTrue(opened.session.isEditingSuspended)
        XCTAssertThrowsError(try opened.session.replaceText("held"))
    }

    func testFailedSelectedRemovalPreservesReentrantOwnerHold() throws {
        let pane = makePane()
        let opened = try pane.createUntitledDraft()
        pane.languageBindingsWillChange = { _ in
            pane.suspendEditing(true)
            pane.detachSources()
        }
        defer { pane.languageBindingsWillChange = { _ in } }
        XCTAssertThrowsError(try pane.requestClose(opened.id))
        XCTAssertFalse(opened.session.isClosed)
        XCTAssertTrue(pane.isEditingSuspended)
        XCTAssertTrue(opened.session.isEditingSuspended)
        XCTAssertTrue(pane.selectedBuffer === opened)
        XCTAssertThrowsError(try opened.session.replaceText("held"))
    }

    func testRollbackThawCallbackCannotLeaveSessionWritableUnderNewOwnerHold() throws {
        let pane = makePane()
        let opened = try pane.createUntitledDraft()
        let observed = EditorObservedFlag()
        pane.languageBindingsWillChange = { _ in
            pane.detachSources()
            withObservationTracking { _ = opened.session.isEditingSuspended } onChange: {
                MainActor.assumeIsolated {
                    observed.set()
                    pane.suspendEditing(true)
                }
            }
        }
        defer { pane.languageBindingsWillChange = { _ in } }
        XCTAssertThrowsError(try pane.requestClose(opened.id))
        XCTAssertTrue(observed.value)
        XCTAssertFalse(opened.session.isClosed)
        XCTAssertTrue(pane.isEditingSuspended)
        XCTAssertTrue(opened.session.isEditingSuspended)
        XCTAssertThrowsError(try opened.session.replaceText("held"))
    }

    func testLanguageBindingCallbacksSurroundSelectionAndSelectedRemovalOnly() throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one.swift")
        let second = try pane.insert(document("two"), displayName: "two.swift")
        let third = try pane.insert(document("three"), displayName: "three.swift")
        var events: [String] = []
        pane.languageBindingsWillChange = { id in
            XCTAssertEqual(id, pane.paneID)
            events.append("will")
        }
        pane.languageBindingsDidChange = { id in
            XCTAssertEqual(id, pane.paneID)
            events.append("did")
        }
        defer {
            pane.languageBindingsWillChange = { _ in }
            pane.languageBindingsDidChange = { _ in }
        }

        try pane.select(first.id)
        XCTAssertEqual(events, ["will", "did"])
        XCTAssertEqual(pane.selectedBufferID, first.id)

        events.removeAll()
        try pane.select(first.id)
        XCTAssertTrue(events.isEmpty, "Selecting the current tab must not churn its binding")
        XCTAssertEqual(try pane.requestClose(second.id), .closed)
        XCTAssertTrue(events.isEmpty, "Closing a background tab must not churn the selected binding")

        pane.languageBindingsWillChange = { _ in
            XCTAssertEqual(pane.selectedBufferID, first.id)
            XCTAssertFalse(first.session.isClosed)
            events.append("will")
        }
        pane.languageBindingsDidChange = { _ in
            XCTAssertTrue(first.session.isClosed)
            XCTAssertEqual(pane.selectedBufferID, third.id)
            events.append("did")
        }
        XCTAssertEqual(try pane.requestClose(first.id), .closed)
        XCTAssertEqual(events, ["will", "did"])
    }

    func testRetirementDuringBindingCallbackPreventsOuterInsertFromResurrectingTab() throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one.swift")
        var callbacks = 0
        pane.languageBindingsWillChange = { _ in
            callbacks += 1
            XCTAssertTrue(pane.retireIfUnmodified())
        }
        pane.languageBindingsDidChange = { _ in callbacks += 1 }
        defer {
            pane.languageBindingsWillChange = { _ in }
            pane.languageBindingsDidChange = { _ in }
        }

        XCTAssertThrowsError(try pane.insert(document("two"), displayName: "two.swift")) { error in
            XCTAssertEqual(error as? EditorPaneError, .changedSinceConfirmation)
        }
        XCTAssertEqual(callbacks, 2)
        XCTAssertTrue(first.session.isClosed)
        XCTAssertTrue(pane.isRetired)
        XCTAssertTrue(pane.buffers.isEmpty)
        XCTAssertNil(pane.selectedBufferID)
    }

    func testSourceDetachmentDuringBindingCallbackPreventsOuterInsert() throws {
        let pane = makePane()
        let first = try pane.insert(document("one", source: source(pane)), displayName: "one.swift")
        var callbacks = 0
        pane.languageBindingsWillChange = { _ in
            callbacks += 1
            pane.detachSources()
        }
        pane.languageBindingsDidChange = { _ in callbacks += 1 }
        defer {
            pane.languageBindingsWillChange = { _ in }
            pane.languageBindingsDidChange = { _ in }
        }

        XCTAssertThrowsError(try pane.insert(document("two"), displayName: "two.swift")) { error in
            XCTAssertEqual(error as? EditorPaneError, .changedSinceConfirmation)
        }
        XCTAssertEqual(callbacks, 2)
        XCTAssertEqual(first.sourceStatus, .detachedSnapshot)
        XCTAssertFalse(first.session.isClosed)
        XCTAssertEqual(pane.buffers.map(\.id), [first.id])
        XCTAssertEqual(pane.selectedBufferID, first.id)
    }

    func testSelectionRechecksTargetAfterBindingCallbackAndPublishesRecovery() throws {
        let pane = makePane()
        let first = try pane.insert(document("one"), displayName: "one.swift")
        let second = try pane.insert(document("two"), displayName: "two.swift")
        var didChange = 0
        pane.languageBindingsWillChange = { _ in first.session.dispose() }
        pane.languageBindingsDidChange = { _ in didChange += 1 }
        defer {
            pane.languageBindingsWillChange = { _ in }
            pane.languageBindingsDidChange = { _ in }
        }

        XCTAssertThrowsError(try pane.select(first.id)) { error in
            XCTAssertEqual(error as? EditorPaneError, .changedSinceConfirmation)
        }
        XCTAssertEqual(didChange, 1)
        XCTAssertEqual(pane.selectedBufferID, second.id)
        XCTAssertTrue(first.session.isClosed)
        XCTAssertFalse(second.session.isClosed)
    }

    func testLanguageBindingCallbacksBracketDetachmentAndSuccessfulRetirement() throws {
        let pane = makePane()
        let opened = try pane.insert(document("base", source: source(pane)), displayName: "source.swift")
        var phase = "detach"
        var events: [String] = []
        pane.languageBindingsWillChange = { _ in
            XCTAssertFalse(opened.session.isClosed)
            if phase == "detach" {
                XCTAssertEqual(opened.sourceStatus, .suppliedBytes)
            } else {
                XCTAssertFalse(pane.isRetired)
            }
            events.append("\(phase)-will")
        }
        pane.languageBindingsDidChange = { _ in
            if phase == "detach" {
                XCTAssertEqual(opened.sourceStatus, .detachedSnapshot)
                XCTAssertFalse(opened.session.isClosed)
            } else {
                XCTAssertTrue(pane.isRetired)
                XCTAssertTrue(opened.session.isClosed)
            }
            events.append("\(phase)-did")
        }
        defer {
            pane.languageBindingsWillChange = { _ in }
            pane.languageBindingsDidChange = { _ in }
        }

        pane.detachSources()
        phase = "retire"
        XCTAssertTrue(pane.retireIfUnmodified())
        XCTAssertEqual(events, ["detach-will", "detach-did", "retire-will", "retire-did"])
    }

    func testFailedRetirementDoesNotPublishLanguageBindingChange() throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "source.swift")
        try opened.session.replaceText("dirty")
        var callbacks = 0
        pane.languageBindingsWillChange = { _ in callbacks += 1 }
        pane.languageBindingsDidChange = { _ in callbacks += 1 }
        defer {
            pane.languageBindingsWillChange = { _ in }
            pane.languageBindingsDidChange = { _ in }
        }

        XCTAssertFalse(pane.retireIfUnmodified())
        XCTAssertEqual(callbacks, 0)
        XCTAssertFalse(opened.session.isClosed)
    }

    func testSourceObservationMustMatchBothWindowAndPane() async throws {
        let pane = makePane()
        let wrongPane = makePane(window: pane.windowID)
        let wrongWindow = own(EditorPaneStore(windowID: UUID(), paneID: pane.paneID))
        for foreign in [wrongPane, wrongWindow] {
            XCTAssertThrowsError(try pane.insert(document("bytes", source: source(foreign)), displayName: "code")) { error in
                XCTAssertEqual(error as? EditorPaneError, .wrongOwner)
            }
        }
        XCTAssertTrue(pane.buffers.isEmpty)
    }

    func testDuplicateAndBufferLimitsLeaveExistingStateUntouched() async throws {
        let pane = makePane()
        let original = document("base")
        let first = try pane.insert(original, displayName: "first")
        XCTAssertThrowsError(try pane.insert(original, displayName: "duplicate")) { error in
            XCTAssertEqual(error as? EditorPaneError, .duplicateDocument)
        }
        for index in 1..<EditorPaneStore.maximumBufferCount {
            try pane.insert(document("\(index)"), displayName: "\(index)")
        }
        let selected = pane.selectedBufferID
        XCTAssertThrowsError(try pane.insert(document("excess"), displayName: "excess")) { error in
            XCTAssertEqual(error as? EditorPaneError, .bufferLimit)
        }
        XCTAssertEqual(pane.buffers.count, EditorPaneStore.maximumBufferCount)
        XCTAssertTrue(pane.buffers[0] === first)
        XCTAssertEqual(pane.selectedBufferID, selected)
    }

    func testInvalidLabelsAndUnknownSelectionOrMoveDoNotMutateTabs() async throws {
        let pane = makePane()
        let opened = try pane.insert(document("base"), displayName: "code")
        for label in ["", "line\nbreak", String(repeating: "x", count: EditorPaneStore.maximumDisplayNameBytes + 1)] {
            XCTAssertThrowsError(try pane.insert(document("new"), displayName: label)) { error in
                XCTAssertEqual(error as? EditorPaneError, .invalidDisplayName)
            }
        }
        XCTAssertThrowsError(try pane.select(UUID()))
        XCTAssertThrowsError(try pane.move(opened.id, to: -1))
        XCTAssertThrowsError(try pane.move(UUID(), to: 0))
        XCTAssertEqual(pane.buffers.map(\.id), [opened.id])
        XCTAssertEqual(pane.selectedBufferID, opened.id)
    }

    private func makePane(window: UUID = UUID()) -> EditorPaneStore {
        own(EditorPaneStore(windowID: window, paneID: UUID()))
    }

    @discardableResult
    private func own(_ pane: EditorPaneStore) -> EditorPaneStore {
        ownedPanes.append(pane)
        return pane
    }

    private func document(_ text: String, source: EditorSourceBinding? = nil) -> EditorDocument {
        EditorDocument(source: source, baseline: try! EditorTextCodec.decode(Data(text.utf8)))
    }

    private func requestIntent(_ pane: EditorPaneStore, _ opened: EditorBufferStore) throws -> EditorCloseIntent {
        _ = try pane.requestClose(opened.id)
        return try XCTUnwrap(pane.pendingClose)
    }

    private func source(_ pane: EditorPaneStore) throws -> EditorSourceBinding {
        try EditorSourceBinding(profileID: LocalProfileID(), windowID: pane.windowID, paneID: pane.paneID,
            grantID: ProjectGrantID(), grantRevision: 1, authorityEpoch: UUID(),
            rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("source.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([2])))
    }
}

@MainActor
private func expectPaneMutationToThrow<Value>(_ operation: () throws -> Value,
                                            file: StaticString = #filePath, line: UInt = #line) {
    do {
        _ = try operation()
        XCTFail("A close-transaction mutation unexpectedly succeeded", file: file, line: line)
    } catch {}
}

private final class EditorObservedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return changed }
    func set() { lock.lock(); changed = true; lock.unlock() }
}
