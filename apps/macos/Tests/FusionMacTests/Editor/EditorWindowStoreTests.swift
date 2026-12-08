import AppKit
import CryptoKit
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class EditorWindowStoreTests: XCTestCase {
    private var ownedWindows: [EditorWindowStore] = []

    override func tearDown() {
        autoreleasepool {
            ownedWindows.flatMap { $0.panes.values }.forEach { $0.retireAfterWindowPreflight() }
            ownedWindows.removeAll()
        }
        super.tearDown()
    }

    func testCopiesKeepExactBaselineAndInertSourceWithFreshIndependentSessions() throws {
        let owner = makeOwner(), pane = UUID()
        try owner.ensurePane(paneID: pane)
        let baseline = try EditorTextCodec.decode(Data([0xef, 0xbb, 0xbf]) + Data("e\u{301}\r\n".utf8))
        let supplied = EditorDocument(source: try source(owner, pane), baseline: baseline)
        let first = try owner.insertCopy(document: supplied, displayName: "name", paneID: pane)
        let second = try owner.insertCopy(document: supplied, displayName: "name", paneID: pane)
        XCTAssertNotEqual(first.id, supplied.id); XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.document.baseline.bytes, supplied.baseline.bytes)
        XCTAssertEqual(first.document.source, supplied.source)
        XCTAssertEqual(first.sourceStatus, .detachedSnapshot)
        XCTAssertEqual(first.session.mode, .editable)
        XCTAssertFalse(first.session === second.session)
        try first.session.replaceText("changed")
        XCTAssertTrue(first.isModified); XCTAssertFalse(second.isModified)
        XCTAssertEqual(second.document.baseline.bytes, supplied.baseline.bytes)
    }

    func testMissingWrongOwnerModifiedAndInvalidLabelCopyDoNotCreatePaneOrReserve() throws {
        let budget = ProjectResourceBudget(), owner = own(EditorWindowStore(windowID: UUID(), budget: ProjectResourceBudget()))
        let target = own(EditorWindowStore(windowID: UUID(), budget: budget)), pane = UUID()
        XCTAssertThrowsError(try target.insertCopy(document: document(), displayName: "name", paneID: pane))
        XCTAssertNil(target.pane(paneID: pane))
        try target.ensurePane(paneID: pane)
        let wrong = EditorDocument(source: try source(owner, pane), baseline: document().baseline)
        XCTAssertThrowsError(try target.insertCopy(document: wrong, displayName: "name", paneID: pane))
        var modified = document(); try modified.replaceText("changed")
        XCTAssertThrowsError(try target.insertCopy(document: modified, displayName: "name", paneID: pane))
        XCTAssertThrowsError(try target.insertCopy(document: document(), displayName: "\n", paneID: pane))
        XCTAssertEqual(target.pane(paneID: pane)?.buffers.count, 0)
        XCTAssertEqual(budget.snapshot().count(.editorBuffer), 0)
    }

    func testSharedWindowAndProcessBufferLimitsRejectWithoutChangingExistingSelection() throws {
        let budget = ProjectResourceBudget()
        let owners = (0..<3).map { _ in own(EditorWindowStore(windowID: UUID(), budget: budget)) }
        for owner in owners.prefix(2) {
            let panes = [UUID(), UUID()]
            for pane in panes { try owner.ensurePane(paneID: pane) }
            for index in 0..<8 { try owner.insertCopy(document: document(), displayName: "copy", paneID: panes[index % 2]) }
            let selected = owner.pane(paneID: panes[0])?.selectedBufferID
            XCTAssertThrowsError(try owner.insertCopy(document: document(), displayName: "excess", paneID: panes[0]))
            XCTAssertEqual(owner.pane(paneID: panes[0])?.selectedBufferID, selected)
            XCTAssertEqual(budget.snapshot().count(.editorBuffer, windowID: owner.windowID), 8)
        }
        let pane = UUID(); try owners[2].ensurePane(paneID: pane)
        XCTAssertThrowsError(try owners[2].insertCopy(document: document(), displayName: "excess", paneID: pane))
        XCTAssertEqual(budget.snapshot().count(.editorBuffer), 16)
        XCTAssertTrue(owners[2].pane(paneID: pane)?.buffers.isEmpty == true)
    }

    func testDisposedRetainedSessionKeepsQuotaUntilPayloadOwnerDeinitializes() throws {
        let budget = ProjectResourceBudget(), owner = own(EditorWindowStore(windowID: UUID(), budget: ProjectResourceBudget()))
        let target = own(EditorWindowStore(windowID: owner.windowID, budget: budget)), pane = UUID()
        let paneStore = try target.ensurePane(paneID: pane)
        weak var weakSession: NativeEditorSession?
        weak var weakView: NSTextView?
        weak var weakStorage: NSTextStorage?
        let viewReleased = expectation(description: "Closed tab native view actually deinitializes")
        let storageReleased = expectation(description: "Closed tab native storage actually deinitializes")
        try EditorPayloadLifetimeObservation.releaseView(viewReleased, releaseOwners: {
            var buffer: EditorBufferStore? = try target.insertCopy(document: document(), displayName: "copy", paneID: pane)
            var retainedSession: NativeEditorSession? = buffer?.session
            weakSession = retainedSession
            let host = NativeEditorMountView(); host.bind(try XCTUnwrap(retainedSession))
            weakView = (host.subviews.first as? NSScrollView)?.documentView as? NSTextView
            weakStorage = weakView?.textStorage
            EditorPayloadLifetimeObservation.observe(try XCTUnwrap(weakView), released: viewReleased)
            EditorPayloadLifetimeObservation.observe(try XCTUnwrap(weakStorage), released: storageReleased)
            XCTAssertEqual(try paneStore.requestClose(try XCTUnwrap(buffer?.id)), .closed)
            buffer = nil
            XCTAssertTrue(retainedSession?.isClosed == true)
            XCTAssertEqual(budget.snapshot().count(.editorBuffer), 1)
            retainedSession = nil
            host.unbind()
        })
        EditorPayloadLifetimeObservation.assertReleased(storageReleased)
        autoreleasepool {
            XCTAssertNil(weakSession)
            XCTAssertNil(weakView); XCTAssertNil(weakStorage)
        }
        XCTAssertEqual(budget.snapshot().count(.editorBuffer), 0)
    }

    func testSnapshotIncludesCleanDirtyAndAbsentRequestedPanes() throws {
        let owner = makeOwner(), first = UUID(), second = UUID(), absent = UUID()
        try owner.ensurePane(paneID: first); try owner.ensurePane(paneID: second)
        try owner.insertCopy(document: document(), displayName: "clean", paneID: first)
        let dirty = try owner.insertCopy(document: document(), displayName: "dirty", paneID: second)
        try dirty.session.replaceText("changed")
        let snapshot = try owner.snapshot(paneIDs: [first, second, absent])
        XCTAssertEqual(snapshot.affectedPaneIDs, [first, second, absent])
        XCTAssertTrue(snapshot.hasModifiedBuffers); XCTAssertTrue(owner.matches(snapshot))
        try owner.ensurePane(paneID: absent)
        XCTAssertFalse(owner.matches(snapshot)); XCTAssertFalse(owner.discard(snapshot))
        XCTAssertFalse(dirty.session.isClosed)
    }

    func testNewCleanTabAndReorderInvalidateFullMembershipSnapshot() throws {
        let owner = makeOwner(), pane = UUID()
        let store = try owner.ensurePane(paneID: pane)
        let first = try owner.insertCopy(document: document(), displayName: "first", paneID: pane)
        let beforeInsert = try owner.snapshot(paneIDs: [pane])
        let second = try owner.insertCopy(document: document(), displayName: "second", paneID: pane)
        XCTAssertFalse(owner.matches(beforeInsert))
        let beforeMove = try owner.snapshot(paneIDs: [pane])
        try store.move(first.id, to: 1)
        XCTAssertFalse(owner.matches(beforeMove)); XCTAssertFalse(owner.discard(beforeMove))
        XCTAssertFalse(first.session.isClosed); XCTAssertFalse(second.session.isClosed)
    }

    func testSelectionAloneInvalidatesExactRecoveryAndDiscardSnapshot() throws {
        let owner = makeOwner(), pane = UUID()
        let store = try owner.ensurePane(paneID: pane)
        let first = try owner.insertCopy(document: document(), displayName: "first", paneID: pane)
        try owner.insertCopy(document: document(), displayName: "second", paneID: pane)
        let snapshot = try owner.snapshot(paneIDs: [pane])
        try store.select(first.id)
        // Full-Quit recovery now preserves the selected tab; old receipts cannot absorb a switch.
        XCTAssertFalse(owner.matches(snapshot))
        XCTAssertFalse(owner.discard(snapshot))
        XCTAssertFalse(first.session.isClosed)
    }

    func testEditUndoABARejectsWholeDiscardWithoutClosingEarlierPane() throws {
        let owner = makeOwner(), first = UUID(), second = UUID()
        try owner.ensurePane(paneID: first); try owner.ensurePane(paneID: second)
        let a = try owner.insertCopy(document: document(), displayName: "first", paneID: first)
        let b = try owner.insertCopy(document: document(), displayName: "second", paneID: second)
        let snapshot = try owner.snapshot(paneIDs: [first, second])
        try b.session.replaceText("changed"); XCTAssertTrue(b.session.undo())
        XCTAssertFalse(b.isModified)
        XCTAssertFalse(owner.discard(snapshot))
        XCTAssertFalse(a.session.isClosed); XCTAssertFalse(b.session.isClosed)
        XCTAssertEqual(owner.panes.count, 2)
    }

    func testDetachmentInvalidatesUnchangedByteSnapshotsAtEachOwnershipLayer() throws {
        let owner = makeOwner(), pane = UUID()
        let store = try owner.ensurePane(paneID: pane)
        let buffer = try owner.insertCopy(document: document(), displayName: "copy", paneID: pane)
        let first = try owner.snapshot(paneIDs: [pane]); buffer.detachSource()
        XCTAssertFalse(owner.matches(first))
        let second = try owner.snapshot(paneIDs: [pane]); store.detachSources()
        XCTAssertFalse(owner.matches(second))
        let third = try owner.snapshot(paneIDs: [pane]); owner.detachSources()
        XCTAssertFalse(owner.matches(third))
        XCTAssertEqual(buffer.document.revision, 1)
        XCTAssertEqual(buffer.document.text, "base")
        XCTAssertFalse(buffer.session.isClosed)
    }

    func testWrongStoreInstanceAndRecreatedPaneRejectOldSnapshot() throws {
        let owner = makeOwner(), other = own(EditorWindowStore(windowID: UUID(), budget: ProjectResourceBudget())), pane = UUID()
        try owner.ensurePane(paneID: pane)
        let snapshot = try owner.snapshot(paneIDs: [pane])
        XCTAssertFalse(other.matches(snapshot))
        let sameWindow = own(EditorWindowStore(windowID: owner.windowID, budget: ProjectResourceBudget()))
        try sameWindow.ensurePane(paneID: pane)
        XCTAssertFalse(sameWindow.matches(snapshot))
        XCTAssertTrue(owner.discard(snapshot))
        try owner.ensurePane(paneID: pane)
        XCTAssertFalse(owner.matches(snapshot))
    }

    func testExactDiscardRetiresOnlyAffectedOwnersOnce() throws {
        let owner = makeOwner(), first = UUID(), second = UUID()
        let firstPane = try owner.ensurePane(paneID: first); try owner.ensurePane(paneID: second)
        let a = try owner.insertCopy(document: document(), displayName: "first", paneID: first)
        let b = try owner.insertCopy(document: document(), displayName: "second", paneID: second)
        try a.session.replaceText("dirty")
        let snapshot = try owner.snapshot(paneIDs: [first])
        XCTAssertTrue(owner.discard(snapshot)); XCTAssertFalse(owner.discard(snapshot))
        XCTAssertTrue(a.session.isClosed); XCTAssertTrue(firstPane.isRetired)
        XCTAssertFalse(b.session.isClosed); XCTAssertNil(owner.pane(paneID: first))
        XCTAssertNotNil(owner.pane(paneID: second))
    }

    func testPendingTabDecisionBlocksWindowSnapshotWithoutReplacingIntent() throws {
        let owner = makeOwner(), pane = UUID()
        let store = try owner.ensurePane(paneID: pane)
        let buffer = try owner.insertCopy(document: document(), displayName: "copy", paneID: pane)
        try buffer.session.replaceText("dirty")
        _ = try store.requestClose(buffer.id)
        let pending = store.pendingClose
        XCTAssertTrue(owner.hasPendingClose)
        XCTAssertThrowsError(try owner.snapshot(paneIDs: [pane]))
        XCTAssertEqual(store.pendingClose, pending)
        XCTAssertFalse(buffer.session.isClosed)
    }

    func testCompositionBlocksPreparationAndLateCompositionInvalidatesDiscard() throws {
        let owner = makeOwner(), pane = UUID(); try owner.ensurePane(paneID: pane)
        let buffer = try owner.insertCopy(document: document(), displayName: "copy", paneID: pane)
        let snapshot = try owner.snapshot(paneIDs: [pane])
        let host = NativeEditorMountView(); host.bind(buffer.session)
        defer { host.unbind(); buffer.session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 4))
        XCTAssertThrowsError(try owner.snapshot(paneIDs: [pane]))
        XCTAssertFalse(owner.discard(snapshot)); XCTAssertFalse(buffer.session.isClosed)
    }

    func testSuspensionBlocksAdmissionButAllowsExactAcceptedDiscardAndThawsText() throws {
        let owner = makeOwner(), pane = UUID(); try owner.ensurePane(paneID: pane)
        let buffer = try owner.insertCopy(document: document(), displayName: "copy", paneID: pane)
        let snapshot = try owner.snapshot(paneIDs: [pane])
        owner.suspendEditing(true)
        XCTAssertThrowsError(try owner.ensurePane(paneID: UUID()))
        XCTAssertThrowsError(try owner.insertCopy(document: document(), displayName: "copy", paneID: pane))
        XCTAssertThrowsError(try buffer.session.replaceText("blocked"))
        XCTAssertTrue(owner.matches(snapshot))
        owner.suspendEditing(false)
        try buffer.session.replaceText("retained")
        XCTAssertEqual(buffer.document.text, "retained")
        let fresh = try owner.snapshot(paneIDs: [pane]); owner.suspendEditing(true)
        XCTAssertTrue(owner.discard(fresh))
    }

    func testSynchronousFreezeCallbackChangingLaterBufferAbortsWholeDiscard() throws {
        let owner = makeOwner(), pane = UUID(); try owner.ensurePane(paneID: pane)
        let first = try owner.insertCopy(document: document(), displayName: "first", paneID: pane)
        let second = try owner.insertCopy(document: document(), displayName: "second", paneID: pane)
        let snapshot = try owner.snapshot(paneIDs: [pane])
        withObservationTracking { _ = first.session.isEditingSuspended } onChange: {
            MainActor.assumeIsolated { try? second.session.replaceText("reentrant newer edit") }
        }
        XCTAssertFalse(owner.discard(snapshot))
        XCTAssertFalse(first.session.isClosed); XCTAssertFalse(second.session.isClosed)
        XCTAssertEqual(second.document.text, "reentrant newer edit")
        XCTAssertFalse(first.session.isEditingSuspended); XCTAssertFalse(second.session.isEditingSuspended)
        XCTAssertEqual(owner.pane(paneID: pane)?.buffers.count, 2)
    }

    func testWindowForwardsPaneBindingCallbacksAndInvalidatesAfterMembershipRemoval() throws {
        let owner = makeOwner(), paneID = UUID()
        let pane = try owner.ensurePane(paneID: paneID)
        var events: [String] = []
        owner.languageBindingsWillChange = { id in
            XCTAssertEqual(id, paneID)
            events.append("will")
        }
        owner.languageBindingsDidChange = { id in
            XCTAssertEqual(id, paneID)
            events.append("did")
        }
        defer {
            owner.languageBindingsWillChange = { _ in }
            owner.languageBindingsDidChange = { _ in }
        }

        let opened = try owner.insertCopy(document: document(), displayName: "copy", paneID: paneID)
        XCTAssertEqual(events, ["will", "did"])
        XCTAssertTrue(pane.selectedBuffer === opened)

        events.removeAll()
        owner.languageBindingsWillChange = { id in
            XCTAssertEqual(id, paneID)
            XCTAssertNil(owner.pane(paneID: id), "Window discard removes membership before pane retirement")
            XCTAssertFalse(opened.session.isClosed)
            events.append("will")
        }
        owner.languageBindingsDidChange = { id in
            XCTAssertEqual(id, paneID)
            XCTAssertNil(owner.pane(paneID: id))
            XCTAssertTrue(opened.session.isClosed)
            events.append("did")
        }
        let snapshot = try owner.snapshot(paneIDs: [paneID])
        XCTAssertTrue(owner.discard(snapshot))
        XCTAssertEqual(events, ["will", "did"])
    }

    func testLanguageBindingCallbackCannotDropWindowEditingHold() throws {
        let owner = makeOwner(), paneID = UUID()
        let pane = try owner.ensurePane(paneID: paneID)
        let existing = try owner.createUntitledDraft(paneID: paneID)
        owner.languageBindingsWillChange = { _ in owner.suspendEditing(true) }
        defer { owner.languageBindingsWillChange = { _ in } }
        XCTAssertThrowsError(try owner.createUntitledDraft(paneID: paneID))
        XCTAssertTrue(owner.isEditingSuspended)
        XCTAssertTrue(pane.isEditingSuspended)
        XCTAssertTrue(existing.session.isEditingSuspended)
        XCTAssertEqual(pane.buffers.count, 1)
        XCTAssertTrue(pane.selectedBuffer === existing)
        XCTAssertThrowsError(try existing.session.replaceText("must remain held"))
    }

    func testLanguageBindingDidChangeCallbackHoldsNewEditor() throws {
        let owner = makeOwner(), paneID = UUID()
        let pane = try owner.ensurePane(paneID: paneID)
        owner.languageBindingsDidChange = { _ in owner.suspendEditing(true) }
        defer { owner.languageBindingsDidChange = { _ in } }
        let opened = try owner.createUntitledDraft(paneID: paneID)
        XCTAssertTrue(owner.isEditingSuspended)
        XCTAssertTrue(pane.isEditingSuspended)
        XCTAssertTrue(opened.session.isEditingSuspended)
        XCTAssertThrowsError(try opened.session.replaceText("must remain held"))
    }

    func testDiscardRollbackReappliesWindowHoldRequestedBySessionThaw() throws {
        let owner = makeOwner(), paneID = UUID()
        let pane = try owner.ensurePane(paneID: paneID)
        let opened = try owner.createUntitledDraft(paneID: paneID)
        let snapshot = try owner.snapshot(paneIDs: [paneID])
        withObservationTracking { _ = opened.session.isEditingSuspended } onChange: {
            MainActor.assumeIsolated {
                pane.detachSources()
                withObservationTracking { _ = opened.session.isEditingSuspended } onChange: {
                    MainActor.assumeIsolated { owner.suspendEditing(true) }
                }
            }
        }
        XCTAssertFalse(owner.discard(snapshot))
        XCTAssertTrue(owner.isEditingSuspended)
        XCTAssertTrue(pane.isEditingSuspended)
        XCTAssertTrue(opened.session.isEditingSuspended)
        XCTAssertFalse(opened.session.isClosed)
        XCTAssertThrowsError(try opened.session.replaceText("held"))
    }

    private func makeOwner() -> EditorWindowStore {
        own(EditorWindowStore(windowID: UUID(), budget: ProjectResourceBudget()))
    }

    func testVerifiedBaselineOnlyRefreshPreservesExactRecoveryReceipt() throws {
        let owner = makeOwner(), paneID = UUID(), pane = try owner.ensurePane(paneID: paneID)
        let buffer = try pane.insert(EditorDocument(source: source(owner, paneID), baseline: document().baseline), displayName: "saved.txt")
        try buffer.session.replaceText("saved revision")
        let prior = try owner.snapshot(paneIDs: [paneID])
        XCTAssertTrue(try reconcileRecoveryBaseline(buffer))
        XCTAssertFalse(owner.matches(prior))
        let refreshed = try XCTUnwrap(owner.refreshCloseSnapshotAfterVerifiedSave(prior, bufferID: buffer.id))
        XCTAssertTrue(owner.matches(refreshed))
        XCTAssertEqual(buffer.document.baseline.text, "saved revision")
    }

    func testVerifiedBaselineRefreshCannotAbsorbTargetSiblingSelectionHistoryOrTabChanges() throws {
        for change in 0..<6 {
            let owner = makeOwner(), paneID = UUID(), pane = try owner.ensurePane(paneID: paneID)
            let target = try pane.insert(EditorDocument(source: source(owner, paneID), baseline: document().baseline), displayName: "target.txt")
            let sibling = try pane.insert(EditorDocument(source: source(owner, paneID), baseline: document().baseline), displayName: "sibling.txt")
            try target.session.replaceText("target revision")
            try sibling.session.replaceText("sibling revision")
            let targetHost = NativeEditorMountView(); targetHost.bind(target.session)
            let siblingHost = NativeEditorMountView(); siblingHost.bind(sibling.session)
            defer { targetHost.unbind(); siblingHost.unbind() }
            let targetView = try XCTUnwrap((targetHost.subviews.first as? NSScrollView)?.documentView as? NSTextView)
            let siblingView = try XCTUnwrap((siblingHost.subviews.first as? NSScrollView)?.documentView as? NSTextView)
            let prior = try owner.snapshot(paneIDs: [paneID])
            XCTAssertTrue(try reconcileRecoveryBaseline(target))
            switch change {
            case 0: try target.session.select(range: NSRange(location: 1, length: 0))
            case 1: try sibling.session.select(range: NSRange(location: 1, length: 0))
            case 2: siblingView.undoManager?.removeAllActions()
            case 3: try pane.select(target.id)
            case 4: targetView.undoManager?.removeAllActions()
            default: try target.session.replaceText("ABA"); XCTAssertTrue(target.session.undo())
            }
            XCTAssertNil(owner.refreshCloseSnapshotAfterVerifiedSave(prior, bufferID: target.id), "Unrelated transition \(change) must not join verified save")
            XCTAssertFalse(owner.discard(prior))
            XCTAssertFalse(target.session.isClosed); XCTAssertFalse(sibling.session.isClosed)
        }
    }

    private func reconcileRecoveryBaseline(_ buffer: EditorBufferStore) throws -> Bool {
        let prior = buffer.document
        return try buffer.session.reconcileSubmittedBaseline(documentID: prior.id,
            expectedBaselineByteCount: prior.baseline.bytes.count,
            expectedBaselineSHA256: SHA256.hash(data: prior.baseline.bytes).map { String(format: "%02x", $0) }.joined(),
            expectedSource: XCTUnwrap(prior.source), submitted: EditorTextCodec.decodeOwnedSubmittedBytes(prior.bytesForExportedCopy(), format: prior.baseline.format),
            committedFileIdentity: ProjectFileIdentity(bytes: Data([3])))
    }

    @discardableResult
    private func own(_ window: EditorWindowStore) -> EditorWindowStore {
        ownedWindows.append(window)
        return window
    }
    private func document() -> EditorDocument { EditorDocument(baseline: try! EditorTextCodec.decode(Data("base".utf8))) }
    private func source(_ owner: EditorWindowStore, _ pane: UUID) throws -> EditorSourceBinding {
        try EditorSourceBinding(profileID: LocalProfileID(), windowID: owner.windowID, paneID: pane,
            grantID: ProjectGrantID(), grantRevision: 1, authorityEpoch: UUID(),
            rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("file".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([2])))
    }
}
