import AppKit
import CryptoKit
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

/// Supplied data and headless AppKit controls only; no receipt or filesystem authority.
@MainActor
final class NativeEditorReconciliationTests: XCTestCase {
    func testReconciliationPreservesControlSelectionUndoAndNewerEdits() throws {
        let session = try makeSession(), host = NativeEditorMountView()
        host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try nativeText(host), original = session.document
        try session.replaceText("B")
        try session.replaceText("C")
        try session.select(range: NSRange(location: 1, length: 0))
        let revision = session.document.revision, undoBytes = session.logicalUndoBytes
        let manager = session.undoManager(for: text)
        XCTAssertTrue(reconcile(session, from: original, submitted: "B"))
        XCTAssertTrue(try nativeText(host) === text)
        XCTAssertTrue(session.undoManager(for: text) === manager)
        XCTAssertEqual(session.selectedRange, NSRange(location: 1, length: 0))
        XCTAssertEqual(session.document.text, "C")
        XCTAssertEqual(session.document.revision, revision)
        XCTAssertEqual(session.logicalUndoBytes, undoBytes)
        XCTAssertTrue(session.document.isModified)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "B")
        XCTAssertFalse(session.document.isModified)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "A")
        XCTAssertTrue(session.document.isModified)
        XCTAssertTrue(session.redo())
        XCTAssertEqual(session.document.text, "B")
        XCTAssertFalse(session.document.isModified)
        XCTAssertTrue(session.redo())
        XCTAssertEqual(session.document.text, "C")
        XCTAssertTrue(session.document.isModified)
    }

    func testActiveMarkedTextSurvivesAndCompletionComparesAgainstNewBaseline() throws {
        let session = try makeSession(), host = NativeEditorMountView()
        host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try nativeText(host), original = session.document
        try session.replaceText("B")
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 1))
        XCTAssertTrue(text.hasMarkedText())
        let markedRange = text.markedRange(), selection = text.selectedRange(), revision = session.document.revision
        XCTAssertTrue(reconcile(session, from: original, submitted: "B"))
        XCTAssertTrue(text.hasMarkedText())
        XCTAssertTrue(session.isComposing)
        XCTAssertEqual(text.markedRange(), markedRange)
        XCTAssertEqual(text.selectedRange(), selection)
        XCTAssertEqual(text.string, "仮")
        XCTAssertEqual(session.document.text, "B")
        XCTAssertEqual(session.document.revision, revision)
        XCTAssertFalse(session.document.isModified)
        text.unmarkText()
        XCTAssertEqual(session.document.text, "仮")
        XCTAssertEqual(session.document.baseline.text, "B")
        XCTAssertTrue(session.document.isModified)
    }

    func testClosedReadOnlyAndStaleReconciliationLeaveSessionUnchanged() throws {
        let session = try makeSession(), original = session.document
        defer { session.dispose() }
        try session.replaceText("B")
        XCTAssertTrue(reconcile(session, from: original, submitted: "B"))
        XCTAssertFalse(reconcile(session, from: original, submitted: "C"))
        let accepted = session.document
        session.dispose()
        XCTAssertFalse(reconcile(session, from: accepted, submitted: "C", target: 4))
        XCTAssertEqual(session.document.baseline.bytes, accepted.baseline.bytes)
        let preview = NativeEditorSession(document: original, mode: .readOnlySnapshot)
        defer { preview.dispose() }
        XCTAssertFalse(reconcile(preview, from: original, submitted: "B"))
        XCTAssertEqual(preview.document.source, original.source)
    }

    func testReentrantReplayAndTextMutationCannotOverwriteReconciliation() throws {
        let session = try makeSession(), host = NativeEditorMountView()
        host.bind(session)
        defer { host.unbind(); session.dispose() }
        try session.replaceText("B")
        let original = session.document, text = try nativeText(host)
        let manager = try XCTUnwrap(session.undoManager(for: text))
        let callback = ReconciliationCallback()
        withObservationTracking { _ = session.document } onChange: {
            MainActor.assumeIsolated {
                callback.fired = true
                XCTAssertFalse(self.reconcile(session, from: original, submitted: "C"))
                do {
                    try session.replaceText("reentrant")
                    XCTFail("Reentrant text mutation must be refused during baseline publication")
                } catch { XCTAssertEqual(error as? NativeEditorError, .editingSuspended) }
                manager.undo()
            }
        }
        XCTAssertTrue(reconcile(session, from: original, submitted: "B"))
        XCTAssertTrue(callback.fired)
        XCTAssertEqual(session.document.text, "B")
        XCTAssertEqual(text.string, "B")
        XCTAssertFalse(session.document.isModified)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "A")
    }

    func testReentrantDisposalJoinsCompletedBaselinePublication() throws {
        let session = try makeSession(), original = session.document
        try session.replaceText("B")
        withObservationTracking { _ = session.document } onChange: {
            MainActor.assumeIsolated { session.dispose() }
        }
        XCTAssertTrue(reconcile(session, from: original, submitted: "B"))
        XCTAssertTrue(session.isClosed)
        XCTAssertEqual(session.document.baseline.text, "B")
        XCTAssertFalse(reconcile(session, from: session.document, submitted: "C", target: 4))
    }

    private func reconcile(_ session: NativeEditorSession, from old: EditorDocument, submitted: String, target: UInt8 = 3) -> Bool {
        session.reconcileSubmittedBaseline(documentID: old.id, expectedBaselineByteCount: old.baseline.bytes.count,
            expectedBaselineSHA256: SHA256.hash(data: old.baseline.bytes).map { String(format: "%02x", $0) }.joined(),
            expectedSource: old.source!, submitted: try! EditorTextCodec.decodeOwnedSubmittedBytes(
                EditorTextCodec.encode(submitted, format: old.baseline.format), format: old.baseline.format),
            committedFileIdentity: try! ProjectFileIdentity(bytes: Data([target])))
    }
    private func makeSession() throws -> NativeEditorSession {
        let source = try EditorSourceBinding(profileID: LocalProfileID(), windowID: UUID(), paneID: UUID(), grantID: ProjectGrantID(),
            grantRevision: 1, authorityEpoch: UUID(), rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("file.txt".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([2])))
        return NativeEditorSession(document: EditorDocument(source: source, baseline: try EditorTextCodec.decode(Data("A".utf8))))
    }
    private func nativeText(_ host: NativeEditorMountView) throws -> NSTextView {
        try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
    }
}

@MainActor private final class ReconciliationCallback { var fired = false }
