import AppKit
import Foundation
import FusionCore
import Observation
import ObjectiveC
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorSuspensionTests: XCTestCase {
    func testErrorUnwindingDisposesHiddenWindowEditorWithoutReplacingOriginalError() throws {
        enum ExpectedFailure: Error { case beforeFocus }
        var cleanupCompleted = false
        var caughtOriginalError = false
        do {
            try autoreleasepool {
                let session = NativeEditorSession(document: document())
                let host = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 350, height: 280))
                let window = NSWindow(contentRect: host.bounds, styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                host.bind(session)
                defer {
                    host.unbind()
                    session.dispose()
                    window.close()
                    XCTAssertTrue(session.isClosed)
                    XCTAssertEqual(session.document.text, "base")
                    XCTAssertEqual(session.document.revision, 1)
                    XCTAssertTrue(host.subviews.isEmpty)
                    cleanupCompleted = true
                }
                XCTAssertFalse(window.isVisible)
                XCTAssertFalse(window.isKeyWindow)
                // Separate error-unwind cleanup from the interactive focus prerequisite.
                throw ExpectedFailure.beforeFocus
            }
        } catch ExpectedFailure.beforeFocus {
            caughtOriginalError = true
        } catch {
            XCTFail("Editor teardown replaced the original error with \(String(reflecting: type(of: error)))")
        }
        XCTAssertTrue(caughtOriginalError)
        XCTAssertTrue(cleanupCompleted)
    }

    func testSuspensionRejectsModelNativeIMEAndDelegateMutationWithoutLosingHistory() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        try session.replaceText("changed")
        let before = session.document, history = session.logicalUndoBytes
        session.suspendEditing(true)
        XCTAssertFalse(session.permitsEditing); XCTAssertFalse(text.isEditable)
        XCTAssertThrowsError(try session.replaceText("blocked")) { XCTAssertEqual($0 as? NativeEditorError, .editingSuspended) }
        text.insertText("blocked", replacementRange: NSRange(location: 0, length: 7))
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 7))
        text.unmarkText()
        XCTAssertFalse(text.hasMarkedText())
        XCTAssertFalse(session.textView(text, shouldChangeTextInRanges: [NSValue(range: NSRange(location: 0, length: 7))], replacementStrings: ["blocked"]))
        XCTAssertEqual(session.document.revision, before.revision)
        XCTAssertEqual(session.document.text, before.text)
        XCTAssertEqual(session.logicalUndoBytes, history)
        XCTAssertFalse(session.undo()); XCTAssertFalse(session.redo())
        session.suspendEditing(false)
        XCTAssertTrue(session.permitsEditing); XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "base")
    }

    func testRetainedUndoManagerCannotUndoRedoOrUndoNestedGroupDuringHold() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        try session.replaceText("changed")
        let manager = try XCTUnwrap(session.undoManager(for: text))
        let revision = session.document.revision
        session.suspendEditing(true)
        manager.undo(); manager.undoNestedGroup()
        XCTAssertEqual(session.document.text, "changed"); XCTAssertEqual(session.document.revision, revision)
        session.suspendEditing(false); XCTAssertTrue(session.undo())
        let undoneRevision = session.document.revision
        session.suspendEditing(true); manager.redo()
        XCTAssertEqual(session.document.text, "base"); XCTAssertEqual(session.document.revision, undoneRevision)
        session.suspendEditing(false); XCTAssertTrue(session.redo())
        XCTAssertEqual(session.document.text, "changed")
    }

    func testFreezeAndThawPublicationRejectReentrantMutationBeforeObservedStateChanges() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        try session.replaceText("changed")
        let manager = try XCTUnwrap(session.undoManager(for: text))
        let before = session.document, history = session.logicalUndoBytes
        let callback = SuspensionCallbackProbe()
        func observeNextTransition() {
            withObservationTracking {
                _ = session.isEditingSuspended
            } onChange: {
                MainActor.assumeIsolated {
                    callback.count += 1
                    XCTAssertFalse(session.permitsEditing)
                    manager.undo(); manager.redo(); manager.undoNestedGroup()
                    expectNativeMutationToThrow(expected: .editingSuspended) { try session.replaceText("reentrant") }
                    text.insertText("reentrant", replacementRange: NSRange(location: 0, length: 7))
                    session.suspendEditing(!session.isEditingSuspended)
                }
            }
        }
        observeNextTransition()
        session.suspendEditing(true)
        XCTAssertEqual(callback.count, 1)
        XCTAssertTrue(session.isEditingSuspended)
        XCTAssertEqual(session.document.revision, before.revision)
        XCTAssertEqual(session.document.text, before.text)
        XCTAssertEqual(text.string, before.text)
        XCTAssertEqual(session.logicalUndoBytes, history)
        observeNextTransition()
        session.suspendEditing(false)
        XCTAssertEqual(callback.count, 2)
        XCTAssertFalse(session.isEditingSuspended)
        XCTAssertEqual(session.document.revision, before.revision)
        XCTAssertEqual(session.document.text, before.text)
        XCTAssertEqual(session.logicalUndoBytes, history)
        XCTAssertTrue(session.undo(), "The held callbacks must not consume native history")
        XCTAssertEqual(session.document.text, "base")
    }

    func testBypassedNativeChangeIsRestoredWhileSuspendedAndSelectionRemainsUsable() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        session.suspendEditing(true)
        text.string = "bypass"
        session.textDidChange(Notification(name: NSText.didChangeNotification, object: text))
        XCTAssertEqual(text.string, "base"); XCTAssertEqual(session.document.text, "base")
        XCTAssertEqual(session.document.revision, 1)
        try session.select(range: NSRange(location: 1, length: 2))
        XCTAssertEqual(session.selectedRange, NSRange(location: 1, length: 2))
        session.suspendEditing(false); try session.replaceText("after hold")
        XCTAssertEqual(session.document.text, "after hold")
    }

    func testDisposalPublicationCannotReopenMutationAdmissionOrRecursivelyDispose() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        try session.replaceText("changed")
        let manager = try XCTUnwrap(session.undoManager(for: text))
        let before = session.document
        let callback = SuspensionCallbackProbe()
        withObservationTracking {
            _ = session.isClosed
        } onChange: {
            MainActor.assumeIsolated {
                callback.count += 1
                session.suspendEditing(false)
                session.dispose()
                XCTAssertFalse(session.permitsEditing)
                XCTAssertNil(session.prepareForClose(), "Terminal admission closes before the observed closed flag changes")
                manager.undo(); manager.redo(); manager.undoNestedGroup()
                expectNativeMutationToThrow { try session.replaceText("reentrant") }
                text.insertText("reentrant", replacementRange: NSRange(location: 0, length: 7))
            }
        }
        session.dispose()
        XCTAssertEqual(callback.count, 1)
        XCTAssertTrue(session.isClosed)
        XCTAssertFalse(session.permitsEditing)
        XCTAssertEqual(session.document.revision, before.revision)
        XCTAssertEqual(session.document.text, before.text)
        XCTAssertEqual(text.string, before.text)
        XCTAssertFalse(session.canUndo)
    }

    func testCompositionPublicationRejectsCloseReplacementAndRetainedNativeHistory() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        try session.replaceText("first"); try session.replaceText("second")
        XCTAssertTrue(session.undo())
        let manager = try XCTUnwrap(session.undoManager(for: text))
        let before = session.document
        let callback = SuspensionCallbackProbe()
        withObservationTracking { _ = session.isComposing } onChange: {
            MainActor.assumeIsolated {
                callback.count += 1
                XCTAssertFalse(session.isComposing)
                XCTAssertFalse(text.hasMarkedText())
                XCTAssertNil(session.prepareForClose())
                expectNativeMutationToThrow(expected: .compositionInProgress) { try session.replaceText("reentrant") }
                XCTAssertFalse(session.undo()); XCTAssertFalse(session.redo())
                manager.undo(); manager.redo(); manager.undoNestedGroup()
                XCTAssertEqual(session.document.revision, before.revision)
                XCTAssertEqual(text.string, before.text)
            }
        }
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 5))
        XCTAssertEqual(callback.count, 1)
        XCTAssertTrue(text.hasMarkedText())
        XCTAssertEqual(session.document.revision, before.revision)
        XCTAssertEqual(session.document.text, before.text)
    }

    func testCompositionPublicationDisposalPreventsLateNativeMarkAndText() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        let callback = SuspensionCallbackProbe()
        withObservationTracking { _ = session.isComposing } onChange: {
            MainActor.assumeIsolated {
                callback.count += 1
                XCTAssertNil(session.prepareForClose())
                session.dispose()
            }
        }
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 4))
        XCTAssertEqual(callback.count, 1)
        XCTAssertTrue(session.isClosed)
        XCTAssertFalse(session.isComposing)
        XCTAssertFalse(text.hasMarkedText())
        XCTAssertEqual(text.string, "base")
        XCTAssertEqual(session.document.text, "base")
        XCTAssertEqual(session.document.revision, 1)
    }

    func testCompositionPublicationSuspensionPreventsLateNativeMarkAndCanResume() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        try session.replaceText("changed")
        let manager = try XCTUnwrap(session.undoManager(for: text))
        let before = session.document
        let callback = SuspensionCallbackProbe()
        withObservationTracking { _ = session.isComposing } onChange: {
            MainActor.assumeIsolated {
                callback.count += 1
                XCTAssertNil(session.prepareForClose())
                session.suspendEditing(true)
            }
        }
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 7))
        XCTAssertEqual(callback.count, 1)
        XCTAssertTrue(session.isEditingSuspended)
        XCTAssertFalse(session.isComposing)
        XCTAssertFalse(text.hasMarkedText())
        XCTAssertEqual(text.string, before.text)
        XCTAssertEqual(session.document.revision, before.revision)
        manager.undo()
        XCTAssertEqual(session.document.revision, before.revision)
        session.suspendEditing(false)
        XCTAssertNotNil(session.prepareForClose(), "A reversible hold must not poison close preparation")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "base")
    }

    func testExistingCompositionIsNotDiscardedAndReadOnlyModeCannotBecomeEditable() throws {
        let session = NativeEditorSession(document: document())
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 4))
        session.suspendEditing(true)
        XCTAssertTrue(text.hasMarkedText()); XCTAssertNil(session.prepareForClose())
        XCTAssertEqual(session.document.text, "base")
        session.suspendEditing(false); text.unmarkText()
        XCTAssertEqual(session.document.text, "仮")
        let preview = NativeEditorSession(document: document(), mode: .readOnlySnapshot)
        preview.suspendEditing(true); preview.suspendEditing(false)
        XCTAssertFalse(preview.permitsEditing)
        XCTAssertThrowsError(try preview.replaceText("blocked"))
        preview.dispose(); preview.suspendEditing(false)
        XCTAssertFalse(preview.permitsEditing)
    }

    func testQuotaFollowsRetainedNativeViewAndStorageAfterDisposedSessionDeinitializes() throws {
        let budget = ProjectResourceBudget()
        let viewReleased = expectation(description: "Native view actually deinitializes")
        let storageReleased = expectation(description: "Native storage actually deinitializes")
        var retainedView: NSTextView?
        var retainedStorage: NSTextStorage?
        weak var weakSession: NativeEditorSession?
        weak var weakView: NSTextView?
        weak var weakStorage: NSTextStorage?
        weak var weakLayout: NSLayoutManager?
        weak var weakContainer: NSTextContainer?
        weak var weakScroll: NSScrollView?
        try autoreleasepool {
            var session: NativeEditorSession? = NativeEditorSession(document: document(),
                payloadReservation: try budget.reserve([.init(.editorBuffer)], windowID: UUID()))
            let host = NativeEditorMountView()
            host.bind(try XCTUnwrap(session))
            retainedView = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
            weakScroll = host.subviews.first as? NSScrollView
            retainedStorage = retainedView?.textStorage
            weakView = retainedView
            weakStorage = retainedStorage
            weakLayout = retainedView?.layoutManager
            weakContainer = retainedView?.textContainer
            EditorPayloadLifetimeObservation.observe(try XCTUnwrap(retainedView), released: viewReleased)
            EditorPayloadLifetimeObservation.observe(try XCTUnwrap(retainedStorage), released: storageReleased)
            weakSession = session
            session?.dispose()
            XCTAssertEqual(retainedView?.string, "base", "Disposal preserves the established detached native-control contract")
            session = nil
            host.unbind()
        }
        autoreleasepool { XCTAssertNil(weakSession) }
        XCTAssertEqual(budget.snapshot().count(.editorBuffer), 1)
        EditorPayloadLifetimeObservation.releaseView(viewReleased, releaseOwners: {
            retainedView = nil
        }, afterViewRelease: {
            XCTAssertEqual(retainedStorage?.string, "base")
            XCTAssertEqual(budget.snapshot().count(.editorBuffer), 1)
            retainedStorage = nil
        })
        EditorPayloadLifetimeObservation.assertReleased(storageReleased)
        autoreleasepool {
            XCTAssertNil(weakView, "The unreferenced native view must release")
            XCTAssertNil(weakStorage, "The unreferenced native storage must release")
            XCTAssertNil(weakLayout, "The unreferenced native layout manager must release")
            XCTAssertNil(weakContainer, "The unreferenced native text container must release")
            XCTAssertNil(weakScroll, "The unreferenced native scroll view must release")
        }
        XCTAssertEqual(budget.snapshot().count(.editorBuffer), 0)
    }

    func testDisposedCompositionDoesNotCommitAndBothItsPayloadAndNextCleanPayloadRelease() throws {
        let budget = ProjectResourceBudget()
        var observations: [DisposedNativePayloadObservation] = []
        for composing in [true, false] {
            let viewReleased = expectation(description: "Disposed \(composing ? "composing" : "clean") native view deinitializes")
            let storageReleased = expectation(description: "Disposed \(composing ? "composing" : "clean") native storage deinitializes")
            try EditorPayloadLifetimeObservation.releaseView(viewReleased, releaseOwners: {
                let session = NativeEditorSession(document: document(),
                    payloadReservation: try budget.reserve([.init(.editorBuffer)], windowID: UUID()))
                let host = NativeEditorMountView(); host.bind(session)
                let view = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
                let storage = try XCTUnwrap(view.textStorage)
                observations.append(DisposedNativePayloadObservation(view: view, storage: storage))
                EditorPayloadLifetimeObservation.observe(view, released: viewReleased)
                EditorPayloadLifetimeObservation.observe(storage, released: storageReleased)
                if composing {
                    view.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 4))
                    XCTAssertTrue(view.hasMarkedText())
                    XCTAssertNil(session.prepareForClose())
                }
                session.dispose()
                XCTAssertFalse(view.hasMarkedText())
                XCTAssertEqual(view.string, "base")
                XCTAssertEqual(storage.string, "base")
                XCTAssertEqual(session.document.text, "base")
                XCTAssertEqual(session.document.revision, 1)
                XCTAssertFalse(session.document.isModified)
                XCTAssertFalse(session.canUndo)
                host.unbind()
            })
            EditorPayloadLifetimeObservation.assertReleased(storageReleased)
        }
        autoreleasepool {
            for observation in observations {
                XCTAssertNil(observation.view); XCTAssertNil(observation.storage)
            }
        }
        XCTAssertEqual(budget.snapshot().count(.editorBuffer), 0)
    }

    private func document() -> EditorDocument { EditorDocument(baseline: try! EditorTextCodec.decode(Data("base".utf8))) }
}

@MainActor
enum EditorPayloadLifetimeObservation {
    private static var associationKey: UInt8 = 0
    static func observe(_ object: AnyObject, released: XCTestExpectation) {
        objc_setAssociatedObject(object, &associationKey, NativePayloadDeinitProbe(released: released), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// AppKit may autorelease text storage while asynchronously releasing its
    /// native view. Own the pool around that exact event; do not wait for storage
    /// deinit while its releasing pool is still open. No production quota changes.
    static func releaseView(_ released: XCTestExpectation, releaseOwners: () throws -> Void,
                            afterViewRelease: () throws -> Void = {},
                            file: StaticString = #filePath, line: UInt = #line) rethrows {
        try autoreleasepool {
            try autoreleasepool(invoking: releaseOwners)
            assertReleased(released, file: file, line: line)
            try autoreleasepool(invoking: afterViewRelease)
        }
    }

    static func assertReleased(_ released: XCTestExpectation,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(XCTWaiter.wait(for: [released], timeout: 2), .completed, file: file, line: line)
    }
}

private final class NativePayloadDeinitProbe {
    private let released: XCTestExpectation
    init(released: XCTestExpectation) { self.released = released }
    deinit { released.fulfill() }
}

@MainActor
private final class DisposedNativePayloadObservation {
    weak var view: NSTextView?
    weak var storage: NSTextStorage?
    init(view: NSTextView, storage: NSTextStorage) { self.view = view; self.storage = storage }
}

@MainActor
private final class SuspensionCallbackProbe {
    var count = 0
}

@MainActor
private func expectNativeMutationToThrow(expected: NativeEditorError? = nil, _ operation: () throws -> Void,
                                        file: StaticString = #filePath, line: UInt = #line) {
    do {
        try operation()
        XCTFail("A held native mutation unexpectedly succeeded", file: file, line: line)
    } catch {
        if let expected { XCTAssertEqual(error as? NativeEditorError, expected, file: file, line: line) }
    }
}
