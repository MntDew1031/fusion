import AppKit
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

/// Admission comes from the real preview transfer; every receipt comes from
/// the real descriptor writer against disposable fixture files.
@MainActor
final class EditorBufferReconciliationTests: XCTestCase {
    func testRealReceiptAdvancesBaselineAndTargetOnceWithoutChangingCurrentRevision() async throws {
        let f = try await ReceiptEditorFixture()
        defer { f.harness.remove() }
        let buffer = f.harness.buffer, before = buffer.document, generation = buffer.sourceGeneration
        XCTAssertTrue(f.enroll())
        XCTAssertFalse(f.enroll())
        XCTAssertFalse(buffer.consumeSourceSaveResult(from: f.harness.operation))
        _ = try await f.harness.execute()
        XCTAssertTrue(buffer.consumeSourceSaveResult(from: f.harness.operation))
        XCTAssertEqual(buffer.document.baseline.bytes, f.harness.proposal)
        XCTAssertEqual(buffer.document.text, before.text)
        XCTAssertEqual(buffer.document.revision, before.revision)
        XCTAssertFalse(buffer.isModified)
        XCTAssertNotEqual(buffer.document.source?.fileIdentity, before.source?.fileIdentity)
        XCTAssertEqual(buffer.document.originalReadSource, before.originalReadSource)
        XCTAssertEqual(buffer.sourceGeneration, generation)
        XCTAssertTrue(f.owners.editors?.isSourceSaveEligible(bufferID: buffer.id, paneID: f.paneID) == true)
        XCTAssertFalse(buffer.consumeSourceSaveResult(from: f.harness.operation))
        XCTAssertEqual(f.harness.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(f.harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
        await f.harness.close()
    }

    func testNewerEditsControlSelectionUndoAndRedoSurviveRealReceipt() async throws {
        let f = try await ReceiptEditorFixture(baseline: Data("A".utf8), proposal: Data("B".utf8))
        defer { f.harness.remove() }
        let buffer = f.harness.buffer, host = NativeEditorMountView()
        host.bind(buffer.session); defer { host.unbind() }
        let view = try nativeText(host), manager = buffer.session.undoManager(for: view)
        XCTAssertTrue(f.enroll())
        try buffer.session.replaceText("C")
        try buffer.session.select(range: NSRange(location: 1, length: 0))
        let revision = buffer.document.revision, undoBytes = buffer.session.logicalUndoBytes
        _ = try await f.harness.execute()
        XCTAssertTrue(buffer.consumeSourceSaveResult(from: f.harness.operation))
        XCTAssertTrue(try nativeText(host) === view)
        XCTAssertTrue(buffer.session.undoManager(for: view) === manager)
        XCTAssertEqual(buffer.session.selectedRange, NSRange(location: 1, length: 0))
        XCTAssertEqual(buffer.document.text, "C"); XCTAssertTrue(buffer.isModified)
        XCTAssertEqual(buffer.document.revision, revision)
        XCTAssertEqual(buffer.session.logicalUndoBytes, undoBytes)
        XCTAssertTrue(buffer.session.undo()); XCTAssertEqual(buffer.document.text, "B"); XCTAssertFalse(buffer.isModified)
        XCTAssertTrue(buffer.session.undo()); XCTAssertEqual(buffer.document.text, "A"); XCTAssertTrue(buffer.isModified)
        XCTAssertTrue(buffer.session.redo()); XCTAssertFalse(buffer.isModified)
        XCTAssertTrue(buffer.session.redo()); XCTAssertEqual(buffer.document.text, "C"); XCTAssertTrue(buffer.isModified)
        await f.harness.close()
    }

    func testRevertedOriginalRemainsDirtyAgainstSubmittedBaseline() async throws {
        let f = try await ReceiptEditorFixture(baseline: Data("A".utf8), proposal: Data("B".utf8))
        defer { f.harness.remove() }
        XCTAssertTrue(f.enroll())
        try f.harness.buffer.session.replaceText("A")
        _ = try await f.harness.execute()
        XCTAssertTrue(f.harness.buffer.consumeSourceSaveResult(from: f.harness.operation))
        XCTAssertEqual(f.harness.buffer.document.text, "A")
        XCTAssertEqual(f.harness.buffer.document.baseline.text, "B")
        XCTAssertTrue(f.harness.buffer.isModified)
        await f.harness.close()
    }

    func testActiveCompositionSurvivesRealReceiptAndCompletesAgainstNewBaseline() async throws {
        let f = try await ReceiptEditorFixture(baseline: Data("A".utf8), proposal: Data("B".utf8))
        defer { f.harness.remove() }
        let buffer = f.harness.buffer, host = NativeEditorMountView()
        host.bind(buffer.session); defer { host.unbind() }
        let view = try nativeText(host)
        XCTAssertTrue(f.enroll())
        view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 1))
        let marked = view.markedRange(), selection = view.selectedRange()
        _ = try await f.harness.execute()
        XCTAssertTrue(buffer.consumeSourceSaveResult(from: f.harness.operation))
        XCTAssertTrue(view.hasMarkedText()); XCTAssertTrue(buffer.session.isComposing)
        XCTAssertEqual(view.markedRange(), marked); XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(view.string, "仮"); XCTAssertEqual(buffer.document.text, "B")
        view.unmarkText()
        XCTAssertEqual(buffer.document.text, "仮"); XCTAssertTrue(buffer.isModified)
        await f.harness.close()
    }

    func testForeignGenericDetachedClosedAndLostOwnerRejectRealReceipt() async throws {
        for mode in 0..<5 {
            let f = try await ReceiptEditorFixture()
            let buffer = f.harness.buffer, before = buffer.document
            XCTAssertTrue(f.enroll())
            _ = try await f.harness.execute()
            switch mode {
            case 0:
                let foreign = EditorBufferStore(document: before, displayName: "generic")
                XCTAssertFalse(foreign.consumeSourceSaveResult(from: f.harness.operation))
                XCTAssertEqual(foreign.document.baseline.bytes, before.baseline.bytes)
                foreign.session.dispose()
            case 1: buffer.detachSource()
            case 2: buffer.session.dispose()
            case 3: f.owners.current = false
            default: f.owners.editors?.pane(paneID: f.paneID)?.retireAfterWindowPreflight()
            }
            XCTAssertFalse(buffer.consumeSourceSaveResult(from: f.harness.operation))
            XCTAssertEqual(buffer.document.baseline.bytes, before.baseline.bytes)
            XCTAssertEqual(buffer.document.source, before.source)
            XCTAssertEqual(f.harness.budget.snapshot().count(.activeSourceSave), 0)
            XCTAssertEqual(f.harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
            await f.harness.close(); f.harness.remove()
        }
    }

    func testNoEnrollmentAndPostExecutionEnrollmentCannotReconcile() async throws {
        let f = try await ReceiptEditorFixture()
        defer { f.harness.remove() }
        let before = f.harness.buffer.document
        _ = try await f.harness.execute()
        XCTAssertFalse(f.enroll())
        XCTAssertFalse(f.harness.buffer.consumeSourceSaveResult(from: f.harness.operation))
        XCTAssertEqual(f.harness.buffer.document.baseline.bytes, before.baseline.bytes)
        XCTAssertEqual(f.harness.budget.snapshot().count(.activeSourceSave), 0)
        await f.harness.close()
    }

    func testGenericSourceInsertionCannotEnrollEvenWithMatchingOperation() async throws {
        let harness = try await T5Harness(retainingVerifiedFixture: false)
        defer { harness.remove() }
        let owners = EditorWindowStore(windowID: harness.windowID, budget: ProjectResourceBudget())
        let source = try XCTUnwrap(harness.buffer.document.source)
        let pane = try owners.ensurePane(paneID: source.paneID)
        _ = try pane.insert(harness.buffer.document, displayName: "generic")
        XCTAssertFalse(owners.enrollSourceSaveReconciliation(operation: harness.operation, bufferID: harness.buffer.id, paneID: source.paneID, ownerIsCurrent: { true }))
        _ = harness.operation.requestCancellation(expecting: harness.operation.key)
        _ = await harness.operation.terminalObservation()
        pane.retireAfterWindowPreflight()
        await harness.close()
    }

    func testReentrantReplayAndEnrollmentRefuseAndDetachCannotReviveSource() async throws {
        let f = try await ReceiptEditorFixture()
        defer { f.harness.remove() }
        let buffer = f.harness.buffer, generation = buffer.sourceGeneration
        XCTAssertTrue(buffer.isSourceSaveQuiescent)
        XCTAssertTrue(f.enroll())
        XCTAssertFalse(buffer.isSourceSaveQuiescent)
        _ = try await f.harness.execute()
        let callback = ReceiptCallbackObservation()
        withObservationTracking { _ = buffer.session.document } onChange: {
            MainActor.assumeIsolated {
                callback.fired = true
                XCTAssertFalse(buffer.consumeSourceSaveResult(from: f.harness.operation))
                XCTAssertFalse(f.enroll())
                buffer.detachSource()
                XCTAssertFalse(buffer.isSourceSaveQuiescent, "Detached status cannot admit a command during result reconciliation")
            }
        }
        XCTAssertTrue(buffer.consumeSourceSaveResult(from: f.harness.operation))
        XCTAssertTrue(callback.fired)
        XCTAssertTrue(buffer.isSourceSaveQuiescent)
        XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
        XCTAssertNotEqual(buffer.sourceGeneration, generation)
        XCTAssertFalse(f.owners.editors?.isSourceSaveEligible(bufferID: buffer.id, paneID: f.paneID) == true)
        XCTAssertEqual(buffer.document.baseline.bytes, f.harness.proposal)
        await f.harness.close()
    }

    func testSourceSaveEnrollmentRemainsNonquiescentDuringReentrantDetachment() async throws {
        let f = try await ReceiptEditorFixture()
        defer { f.harness.remove() }
        let buffer = f.harness.buffer
        var detachedDuringEnrollment = false
        let enrolled = f.owners.editors?.enrollSourceSaveReconciliation(operation: f.harness.operation,
            bufferID: buffer.id, paneID: f.paneID, ownerIsCurrent: {
                if !buffer.isSourceSaveQuiescent {
                    detachedDuringEnrollment = true
                    buffer.detachSource()
                    XCTAssertFalse(buffer.isSourceSaveQuiescent, "Enrollment has not returned yet")
                }
                return true
            })
        XCTAssertTrue(detachedDuringEnrollment)
        XCTAssertEqual(enrolled, false)
        XCTAssertEqual(buffer.sourceStatus, .detachedSnapshot)
        XCTAssertTrue(buffer.isSourceSaveQuiescent)
        _ = f.harness.operation.requestCancellation(expecting: f.harness.operation.key)
        _ = await f.harness.operation.terminalObservation()
        await f.harness.close()
    }

    func testExplicitReceiptFormatsPreserveLiteralFEFFMixedEndingsAndUnicode() async throws {
        let cases: [(Data, String)] = [
            (Data("A".utf8), "\u{FEFF}\u{FEFF}e\u{301}\r\né\r\n"),
            (Data([0xef, 0xbb, 0xbf]) + Data("A".utf8), "\u{FEFF}e\u{301}\r\né\n"),
            (Data("A".utf8), ""),
            (Data("A".utf8), String(repeating: "x", count: EditorTextLimits.maximumFileBytes))
        ]
        for (baseline, text) in cases {
            let prefix = baseline.starts(with: [0xef, 0xbb, 0xbf]) ? Data([0xef, 0xbb, 0xbf]) : Data()
            let proposal = prefix + Data(text.utf8)
            let f = try await ReceiptEditorFixture(baseline: baseline, proposal: proposal, proposedText: text)
            XCTAssertTrue(f.enroll())
            _ = try await f.harness.execute()
            XCTAssertTrue(f.harness.buffer.consumeSourceSaveResult(from: f.harness.operation))
            XCTAssertEqual(f.harness.buffer.document.baseline.bytes, proposal)
            XCTAssertEqual(Data(f.harness.buffer.document.baseline.text.utf8), Data(text.utf8))
            XCTAssertFalse(f.harness.buffer.isModified)
            await f.harness.close(); f.harness.remove()
        }
    }

    func testStaleRevisionCannotEnrollAndStaleBaselineTargetCannotConsume() async throws {
        let staleRevision = try await ReceiptEditorFixture()
        defer { staleRevision.harness.remove() }
        try staleRevision.harness.buffer.session.replaceText("later")
        XCTAssertFalse(staleRevision.enroll())
        _ = try await staleRevision.harness.execute()
        XCTAssertFalse(staleRevision.harness.buffer.consumeSourceSaveResult(from: staleRevision.harness.operation))
        let f = try await ReceiptEditorFixture()
        defer { f.harness.remove() }
        let buffer = f.harness.buffer, old = buffer.document
        XCTAssertTrue(f.enroll())
        _ = try await f.harness.execute()
        // Exercise the already accepted package data seam to make the enrolled
        // baseline/target stale; this does not manufacture a native save receipt.
        XCTAssertTrue(try buffer.session.reconcileSubmittedBaseline(documentID: old.id,
            expectedBaselineByteCount: old.baseline.bytes.count,
            expectedBaselineSHA256: ProjectFileWriteRecoveryStore.sha256(old.baseline.bytes),
            expectedSource: XCTUnwrap(old.source), submitted: EditorTextCodec.decode(Data("other".utf8)),
            committedFileIdentity: ProjectFileIdentity(bytes: Data([55]))))
        let current = buffer.document
        XCTAssertFalse(buffer.consumeSourceSaveResult(from: f.harness.operation))
        XCTAssertEqual(buffer.document.baseline.bytes, current.baseline.bytes)
        XCTAssertEqual(buffer.document.source, current.source)
        XCTAssertEqual(f.harness.budget.snapshot().count(.activeSourceSave), 0)
        await f.harness.close(); await staleRevision.harness.close()
    }

    func testDroppingPreparedOperationCancelsAndDrainsWhileEditorSurvives() async throws {
        let f = try await ReceiptEditorFixture()
        defer { f.harness.remove() }
        _ = f.harness.operation.requestCancellation(expecting: f.harness.operation.key)
        _ = await f.harness.operation.terminalObservation()
        let buffer = f.harness.buffer
        let ticket = try XCTUnwrap(buffer.makeFileWriteConsentOwnerTicket(
            selection: f.harness.operation.key.accessKey.context.selection,
            paneID: f.paneID, bufferID: buffer.id, documentID: buffer.document.id,
            sourceGeneration: buffer.sourceGeneration))
        let consent = try f.harness.broker.request(ticket: ticket)
        let authorization = try f.harness.broker.confirmConsent(id: consent.id)
        let request = try await f.harness.service.beginFileWriteSelection(authorization: authorization)
        let callback = try request.selectedProjectFolder(f.harness.fixture.projectRoot)
        let lease = try await f.harness.service.fileWriteLease(selection: callback)
        let cancellationEntered = expectation(description: "Dropped prepared operation enters terminal drain")
        var operation: ProjectFileWriteOperation? = try await lease.claimOperation(expecting: lease.key,
            terminalCapturedCheckpoint: { cancellationEntered.fulfill() })
        weak var dropped = operation
        XCTAssertTrue(try f.owners.editors?.enrollSourceSaveReconciliation(operation: XCTUnwrap(operation),
            bufferID: buffer.id, paneID: f.paneID, ownerIsCurrent: { true }) == true)
        operation = nil
        XCTAssertNil(dropped)
        await fulfillment(of: [cancellationEntered], timeout: 2)
        // Join the already-entered cancellation drain through the real service.
        // The editor itself remains open and retains its current text/history.
        await f.harness.close()
        XCTAssertFalse(buffer.session.isClosed)
        XCTAssertTrue(buffer.isModified)
        XCTAssertEqual(f.harness.budget.snapshot().count(.activeSourceSave), 0)
        XCTAssertEqual(f.harness.budget.snapshot().count(.retainedSourceSaveByte), 0)
        XCTAssertEqual(try Data(contentsOf: f.harness.sourceURL), f.harness.baseline)
    }

    func testSecondSaveUsesExchangedTargetAndFreshBaseline() async throws {
        let f = try await ReceiptEditorFixture()
        defer { f.harness.remove() }
        let buffer = f.harness.buffer
        XCTAssertTrue(f.enroll())
        _ = try await f.harness.execute()
        XCTAssertTrue(buffer.consumeSourceSaveResult(from: f.harness.operation))
        let firstTarget = try XCTUnwrap(buffer.document.source?.fileIdentity)
        try buffer.session.replaceText("C")
        let ticket = try XCTUnwrap(buffer.makeFileWriteConsentOwnerTicket(
            selection: f.harness.operation.key.accessKey.context.selection,
            paneID: f.paneID, bufferID: buffer.id, documentID: buffer.document.id,
            sourceGeneration: buffer.sourceGeneration))
        let consent = try f.harness.broker.request(ticket: ticket)
        let authorization = try f.harness.broker.confirmConsent(id: consent.id)
        let request = try await f.harness.service.beginFileWriteSelection(authorization: authorization)
        let callback = try request.selectedProjectFolder(f.harness.fixture.projectRoot)
        let lease = try await f.harness.service.fileWriteLease(selection: callback)
        let operation = try await lease.claimOperation(expecting: lease.key)
        XCTAssertEqual(operation.key.accessKey.oldSourceIdentity, firstTarget)
        XCTAssertTrue(f.owners.editors?.enrollSourceSaveReconciliation(operation: operation, bufferID: buffer.id, paneID: f.paneID, ownerIsCurrent: { true }) == true)
        _ = try await ProjectFileWriter(coordinatorFactory: ProjectFileWriteCoordinatorFactory(), worker: ProjectFileWriteCommitWorker(store:
            ProjectFileWriteRecoveryStore(appRoot: f.harness.fixture.appRoot, budget: f.harness.budget))).execute(operation)
        XCTAssertTrue(buffer.consumeSourceSaveResult(from: operation))
        XCTAssertEqual(buffer.document.baseline.bytes, Data("C".utf8))
        XCTAssertEqual(try Data(contentsOf: f.harness.sourceURL), Data("C".utf8))
        XCTAssertNotEqual(buffer.document.source?.fileIdentity, firstTarget)
        XCTAssertFalse(buffer.isModified)
        await f.harness.close()
    }

    func testForeignOperationDoesNotClaimEnrolledOperationAndExplicitDiscardRefusesReceipt() async throws {
        let f = try await ReceiptEditorFixture(), foreign = try await ReceiptEditorFixture()
        defer { f.harness.remove(); foreign.harness.remove() }
        XCTAssertTrue(f.enroll())
        _ = try await foreign.harness.execute()
        XCTAssertFalse(f.harness.buffer.consumeSourceSaveResult(from: foreign.harness.operation))
        f.harness.buffer.discardSourceSaveReconciliation(for: foreign.harness.operation)
        _ = try await f.harness.execute()
        XCTAssertTrue(f.harness.buffer.consumeSourceSaveResult(from: f.harness.operation))
        let discarded = try await ReceiptEditorFixture()
        defer { discarded.harness.remove() }
        XCTAssertTrue(discarded.enroll())
        discarded.harness.buffer.discardSourceSaveReconciliation(for: discarded.harness.operation)
        _ = try await discarded.harness.execute()
        XCTAssertFalse(discarded.harness.buffer.consumeSourceSaveResult(from: discarded.harness.operation))
        XCTAssertTrue(discarded.harness.buffer.isModified)
        await discarded.harness.close(); await foreign.harness.close(); await f.harness.close()
    }

    private func nativeText(_ host: NativeEditorMountView) throws -> NSTextView {
        try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
    }
}

@MainActor
private final class ReceiptCallbackObservation { var fired = false }

@MainActor
private final class ReceiptEditorOwners {
    var editors: EditorWindowStore?
    var current = true
    func makeBuffer(source: EditorSourceBinding, baseline: Data, selection: ProjectSelectionContext, budget: ProjectResourceBudget) async throws -> EditorBufferStore {
        let editors = EditorWindowStore(windowID: source.windowID, budget: budget)
        self.editors = editors
        try editors.ensurePane(paneID: source.paneID)
        let preview = ProjectFilePreviewStore(windowID: source.windowID, access: ReceiptPreviewAccess(), reader: ReceiptPreviewReader(bytes: baseline), budget: budget)
        let entry = try ProjectEntry(id: .init(grantID: source.grantID, relativePath: source.relativePath), kind: .regularFile, fileIdentity: source.fileIdentity)
        XCTAssertTrue(preview.request(selection: selection, entry: entry, paneID: source.paneID, authorityEpoch: source.authorityEpoch, isCurrent: { [weak self] in self?.current == true }))
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        await preview.drain()
        return try preview.openInEditor(into: editors, previewID: XCTUnwrap(preview.consent?.id), documentID: XCTUnwrap(preview.document?.id), paneID: source.paneID)
    }
}

@MainActor
private final class ReceiptEditorFixture {
    let owners: ReceiptEditorOwners
    let harness: T5Harness
    var paneID: UUID { harness.operation.key.accessKey.context.paneID }
    init(baseline: Data = Data("A".utf8), proposal: Data = Data("B".utf8), proposedText: String? = nil) async throws {
        let owners = ReceiptEditorOwners(); self.owners = owners
        harness = try await T5Harness(retainingVerifiedFixture: false, bufferFactory: { source, baseline, selection, budget in
            try await owners.makeBuffer(source: source, baseline: baseline, selection: selection, budget: budget)
        }, baseline: baseline, proposal: proposal, proposedTextOverride: proposedText)
    }
    func enroll() -> Bool {
        owners.editors?.enrollSourceSaveReconciliation(operation: harness.operation, bufferID: harness.buffer.id, paneID: paneID, ownerIsCurrent: { [weak owners] in owners?.current == true }) == true
    }
}

private actor ReceiptPreviewAccess: ProjectContentAccessServing {
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease {
        try await authorization.validateOwner()
        return ReceiptPreviewLease(source: authorization.source)
    }
}
private actor ReceiptPreviewLease: ProjectContentReadLease {
    nonisolated let source: EditorSourceBinding
    nonisolated let descriptor: Int32 = -1
    private var claimed = false, closed = false
    init(source: EditorSourceBinding) { self.source = source }
    func claim() throws { guard !claimed, !closed else { throw ProjectError.cancelled }; claimed = true }
    func validate() throws { guard !closed else { throw ProjectError.cancelled } }
    func close() { closed = true }
}
private struct ReceiptPreviewReader: ProjectFileContentReading {
    let bytes: Data
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        try await lease.claim(); try await lease.validate(); await lease.close()
        return EditorDocument(source: lease.source, baseline: try EditorTextCodec.decode(bytes))
    }
}
