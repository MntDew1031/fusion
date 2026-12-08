import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeFileAssistanceStoreTests: XCTestCase {
    func testPreparationIntentIsReadOnlyAndRejectsRecaptureRevisionAndInvalidation() throws {
        let f = try Fixture(text: "before")
        let empty = try f.store.capturePreparationIntent(scope: f.scope)
        XCTAssertTrue(f.store.matchesPreparationIntent(empty))
        try f.capture()
        XCTAssertFalse(f.store.matchesPreparationIntent(empty))
        let first = try f.store.capturePreparationIntent(scope: f.scope)
        XCTAssertTrue(f.store.matchesPreparationIntent(first))
        XCTAssertNotNil(f.store.contextPresentation)
        try f.capture()
        XCTAssertFalse(f.store.matchesPreparationIntent(first))
        let recaptured = try f.store.capturePreparationIntent(scope: f.scope)
        try f.buffer.session.replaceText("changed")
        XCTAssertFalse(f.store.matchesPreparationIntent(recaptured))
        try f.capture()
        let valid = try f.store.capturePreparationIntent(scope: f.scope)
        let lease = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "ordinary-send"))
        XCTAssertFalse(f.store.matchesPreparationIntent(valid))
        f.store.finish(lease: lease, restoreContext: true)
        let restored = try f.store.capturePreparationIntent(scope: f.scope)
        f.store.invalidate()
        XCTAssertFalse(f.store.matchesPreparationIntent(restored))
    }

    func testCaptureAndOneShotReviewBindExactOwnersAndPreserveText() throws {
        let f = try Fixture(text: "\u{FEFF}before\r\ne\u{301}")
        try f.capture()
        let lease = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "request"))
        XCTAssertEqual(Array(try XCTUnwrap(lease.context.text).utf8), Array(f.buffer.document.text.utf8))
        let proposed = "\u{FEFF}after\r\n"
        try f.store.stage(.init(contextID: lease.context.contextID, mode: .replace, text: proposed), lease: lease, requestID: "request")
        let messageID = UUID()
        XCTAssertTrue(f.store.publish(lease: lease, scope: f.scope, messageID: messageID))
        let review = try XCTUnwrap(f.store.reviewPresentation)
        XCTAssertEqual(review.messageID, messageID)
        var applied = 0
        try f.store.consumeReview(id: review.id, scope: f.scope) { input in
            applied += 1
            XCTAssertTrue(input.buffer === f.buffer)
            XCTAssertEqual(Array(input.text.utf8), Array(proposed.utf8))
            XCTAssertEqual(input.format, .utf8)
            XCTAssertThrowsError(try f.store.consumeReview(id: review.id, scope: f.scope) { _ in applied += 10 })
        }
        XCTAssertEqual(applied, 1)
        XCTAssertThrowsError(try f.store.consumeReview(id: review.id, scope: f.scope) { _ in applied += 10 })
        XCTAssertEqual(f.buffer.document.text, "\u{FEFF}before\r\ne\u{301}") // Owner itself never applies or writes.
    }

    func testChangedRevisionIncludingUndoABADetachAndOuterOwnerRejectReview() throws {
        for change in ["revision", "aba", "detach", "outer"] {
            let f = try Fixture(text: "before")
            try f.capture()
            let lease = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: change))
            try f.store.stage(.init(contextID: lease.context.contextID, mode: .replace, text: "after"), lease: lease, requestID: change)
            XCTAssertTrue(f.store.publish(lease: lease, scope: f.scope, messageID: UUID()))
            let reviewID = try XCTUnwrap(f.store.reviewPresentation?.id)
            switch change {
            case "revision": try f.buffer.session.replaceText("newer")
            case "aba": try f.buffer.session.replaceText("newer"); try f.buffer.session.replaceText("before")
            case "detach": f.buffer.detachSource()
            default: f.isCurrent = false
            }
            XCTAssertThrowsError(try f.store.consumeReview(id: reviewID, scope: f.scope) { _ in XCTFail("Applied stale \(change)") })
            XCTAssertNil(f.store.reviewPresentation)
        }
    }

    func testForeignRunContextScopeAndReplayCannotPublish() throws {
        let f = try Fixture(text: "before"); try f.capture()
        let lease = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "a"))
        let proposal = try NativeRuntimeFileProposal(contextID: lease.context.contextID, mode: .replace, text: "after")
        XCTAssertThrowsError(try f.store.stage(proposal, lease: lease, requestID: "b"))
        XCTAssertThrowsError(try f.store.stage(.init(contextID: UUID().uuidString.lowercased(), mode: .replace, text: "after"), lease: lease, requestID: "a"))
        try f.store.stage(proposal, lease: lease, requestID: "a")
        XCTAssertThrowsError(try f.store.stage(proposal, lease: lease, requestID: "a"))
        let foreign = NativeFileAssistanceStore.Scope(windowID: f.window.windowID, paneID: f.scope.paneID,
            threadID: UUID(), selectionGeneration: f.scope.selectionGeneration)
        XCTAssertFalse(f.store.publish(lease: lease, scope: foreign, messageID: UUID()))
        f.store.invalidate()
        XCTAssertFalse(f.store.publish(lease: lease, scope: f.scope, messageID: UUID()))
        XCTAssertNil(f.store.reviewPresentation)
    }

    func testCancellationRetainsBudgetUntilRunLeaseDrainsAndNoDoubleRelease() throws {
        let f = try Fixture(text: "before"); try f.capture()
        var lease = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "a")) as NativeFileAssistanceStore.RunLease?
        XCTAssertEqual(f.budget.snapshot().count(.retainedFileAssistanceByte), NativeFileAssistanceStore.reservationBytes)
        f.store.invalidate()
        XCTAssertEqual(f.budget.snapshot().count(.retainedFileAssistanceByte), NativeFileAssistanceStore.reservationBytes)
        f.store.finish(lease: lease, restoreContext: false)
        lease = nil
        XCTAssertEqual(f.budget.snapshot().count(.retainedFileAssistanceByte), 0)
        f.store.invalidate()
        XCTAssertEqual(f.budget.snapshot().count(.retainedFileAssistanceByte), 0)
    }

    func testFailedRunRetainsContextButRetryMintsFreshContextAndCreateHasNoText() throws {
        let f = try Fixture(text: "before"); try f.capture()
        let first = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "a"))
        f.store.finish(lease: first, restoreContext: true)
        let second = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "b"))
        XCTAssertNotEqual(first.context.contextID, second.context.contextID)
        XCTAssertEqual(second.context.text, "before")
        f.store.invalidate()
        try f.capture(mode: .create)
        let create = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "c"))
        XCTAssertNil(create.context.text); XCTAssertNil(create.context.displayName)
        try f.store.stage(.init(contextID: create.context.contextID, mode: .create, text: "", suggestedName: "new.swift"), lease: create, requestID: "c")
        XCTAssertTrue(f.store.publish(lease: create, scope: f.scope, messageID: UUID()))
        XCTAssertEqual(f.store.reviewPresentation?.proposedText, "")
        XCTAssertEqual(f.pane.buffers.count, 1)
    }

    func testTemporaryEditorSuspensionPreservesReviewForExplicitRetry() throws {
        let f = try Fixture(text: "before"); try f.capture()
        let lease = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "a"))
        try f.store.stage(.init(contextID: lease.context.contextID, mode: .replace, text: "after"), lease: lease, requestID: "a")
        XCTAssertTrue(f.store.publish(lease: lease, scope: f.scope, messageID: UUID()))
        let id = try XCTUnwrap(f.store.reviewPresentation?.id)
        f.buffer.session.suspendEditing(true)
        XCTAssertThrowsError(try f.store.consumeReview(id: id, scope: f.scope) { _ in XCTFail("Applied suspended editor") })
        XCTAssertEqual(f.store.reviewPresentation?.id, id)
    }

    func testReservationCeilingsAndOversizedContextLeaveExistingReviewIntact() throws {
        let f = try Fixture(text: "before"); try f.capture()
        let second = NativeFileAssistanceStore(windowID: f.window.windowID, paneID: UUID(), budget: f.budget)
        let scope = NativeFileAssistanceStore.Scope(windowID: f.window.windowID, paneID: second.paneID, threadID: nil, selectionGeneration: 0)
        try second.capture(scope: scope, editorWindow: f.window, editorPaneID: f.pane.paneID, mode: .create, ownerIsCurrent: { true })
        XCTAssertThrowsError(try f.capture()) { XCTAssertEqual($0 as? NativeFileAssistanceStore.Failure, .capacity) }
        XCTAssertEqual(f.budget.snapshot().count(.retainedFileAssistanceByte), 2 * NativeFileAssistanceStore.reservationBytes)
        second.invalidate()
        try f.buffer.session.replaceText(String(repeating: "é", count: 8193))
        XCTAssertThrowsError(try f.capture()) {
            XCTAssertEqual($0 as? NativeFileAssistanceStore.Failure, .fileTooLarge)
            XCTAssertEqual($0.localizedDescription, "This file is too large for file assistance (16 KB limit).")
        }
        XCTAssertEqual(f.budget.snapshot().count(.retainedFileAssistanceByte), NativeFileAssistanceStore.reservationBytes)
    }

    func testRetainedReviewPresentationKeepsBudgetUntilReleasedAndNewCaptureClearsStaleError() throws {
        let f = try Fixture(text: "before"); try f.capture()
        var lease: NativeFileAssistanceStore.RunLease? = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "a"))
        try f.store.stage(.init(contextID: try XCTUnwrap(lease).context.contextID, mode: .replace, text: "after"),
            lease: try XCTUnwrap(lease), requestID: "a")
        f.isCurrent = false
        XCTAssertFalse(f.store.publish(lease: try XCTUnwrap(lease), scope: f.scope, messageID: UUID()))
        XCTAssertNotNil(f.store.errorMessage)
        lease = nil; f.isCurrent = true
        try f.capture(); XCTAssertNil(f.store.errorMessage)
        lease = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "b"))
        try f.store.stage(.init(contextID: try XCTUnwrap(lease).context.contextID, mode: .replace, text: "after"),
            lease: try XCTUnwrap(lease), requestID: "b")
        XCTAssertTrue(f.store.publish(lease: try XCTUnwrap(lease), scope: f.scope, messageID: UUID()))
        var presentation = f.store.reviewPresentation
        lease = nil; f.store.invalidate()
        XCTAssertEqual(presentation?.proposedText, "after")
        XCTAssertEqual(f.budget.snapshot().count(.retainedFileAssistanceByte), NativeFileAssistanceStore.reservationBytes)
        presentation = nil
        XCTAssertEqual(f.budget.snapshot().count(.retainedFileAssistanceByte), 0)
    }

    func testReentrantOwnerInvalidationCannotPublishOrConsume() throws {
        let f = try Fixture(text: "before")
        var shouldInvalidate = false
        try f.store.capture(scope: f.scope, editorWindow: f.window, editorPaneID: f.pane.paneID,
            mode: .replace, ownerIsCurrent: {
                if shouldInvalidate { f.store.invalidate() }
                return true
            })
        let lease = try XCTUnwrap(f.store.begin(scope: f.scope, requestID: "a"))
        try f.store.stage(.init(contextID: lease.context.contextID, mode: .replace, text: "after"), lease: lease, requestID: "a")
        shouldInvalidate = true
        XCTAssertFalse(f.store.publish(lease: lease, scope: f.scope, messageID: UUID()))
        XCTAssertNil(f.store.reviewPresentation)
    }

    @MainActor private final class Fixture {
        let budget = ProjectResourceBudget()
        let window: EditorWindowStore
        let pane: EditorPaneStore
        let buffer: EditorBufferStore
        let store: NativeFileAssistanceStore
        let scope: NativeFileAssistanceStore.Scope
        var isCurrent = true
        init(text: String) throws {
            let windowID = UUID(), paneID = UUID(), chatPaneID = UUID()
            window = EditorWindowStore(windowID: windowID, budget: budget)
            pane = try window.ensurePane(paneID: paneID)
            buffer = try pane.insert(EditorDocument(baseline: EditorTextCodec.decode(Data())), displayName: "example.swift")
            try buffer.session.replaceText(text)
            store = NativeFileAssistanceStore(windowID: windowID, paneID: chatPaneID, budget: budget)
            scope = .init(windowID: windowID, paneID: chatPaneID, threadID: nil, selectionGeneration: 0)
        }
        func capture(mode: NativeRuntimeFileMode = .replace) throws {
            try store.capture(scope: scope, editorWindow: window, editorPaneID: pane.paneID, mode: mode,
                ownerIsCurrent: { [weak self] in self?.isCurrent == true })
        }
    }
}
