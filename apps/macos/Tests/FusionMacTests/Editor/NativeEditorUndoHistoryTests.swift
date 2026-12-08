import AppKit
import CryptoKit
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorUndoHistoryTests: XCTestCase {
    func testActualTypingDeletionAndMultiSelectionPreserveUndoRedoCursor() throws {
        let (session, host, text) = try mounted("a_b_c")
        defer { host.unbind(); session.dispose() }
        text.setSelectedRange(NSRange(location: 5, length: 0))
        text.insertText("_d", replacementRange: NSRange(location: 5, length: 0))
        text.deleteBackward(nil)
        XCTAssertEqual(session.document.text, "a_b_c_")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "a_b_c_d")
        text.setSelectedRanges([NSValue(range: NSRange(location: 0, length: 1)),
                                NSValue(range: NSRange(location: 4, length: 1))], affinity: .upstream, stillSelecting: false)
        let record = try session.undoHistorySnapshot()
        XCTAssertEqual(record.edits.count, 2)
        XCTAssertEqual(record.cursor, 1)
        XCTAssertEqual(text.selectionAffinity, .upstream)
        XCTAssertTrue(session.canRedo)
        XCTAssertTrue(session.redo()); XCTAssertEqual(session.document.text, "a_b_c_")
        XCTAssertTrue(session.undo()); XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "a_b_c")
        XCTAssertFalse(session.document.isModified)
        XCTAssertNil(session.document.source)
    }

    func testActualIMEUnmarkAndFinalInsertEachKeepOneLogicalGroup() throws {
        for finalInsert in [false, true] {
            let (session, host, text) = try mounted("original")
            defer { host.unbind(); session.dispose() }
            text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                replacementRange: NSRange(location: 0, length: 8))
            text.setMarkedText("仮名", selectedRange: NSRange(location: 2, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertThrowsError(try session.undoHistorySnapshot())
            if finalInsert { text.insertText("確定", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            else { text.unmarkText() }
            let record = try session.undoHistorySnapshot()
            XCTAssertEqual(record.edits.count, 1)
            XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, "original")
            XCTAssertFalse(session.canUndo)
            XCTAssertTrue(session.redo()); XCTAssertEqual(session.document.text, finalInsert ? "確定" : "仮名")
        }
    }

    func testVerifiedAgentReplacementPreservesTextUndoAndSourceBinding() throws {
        let session = try boundSession()
        defer { session.dispose() }
        let prior = session.document
        session.suspendEditing(true)
        XCTAssertTrue(session.reconcileAgentReplacement(expected: prior,
            submitted: try EditorTextCodec.decode(Data("agent result".utf8)),
            committedIdentity: try ProjectFileIdentity(bytes: Data([3]))))
        session.suspendEditing(false)
        let record = try session.undoHistorySnapshot()
        XCTAssertEqual(record.edits.map(\.action), [.agentEdit])
        XCTAssertNotNil(session.document.source)
        XCTAssertFalse(session.document.isModified)
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "before")
        XCTAssertTrue(session.document.isModified)
        XCTAssertTrue(session.redo())
        XCTAssertEqual(session.document.text, "agent result")
        XCTAssertFalse(session.document.isModified)
    }

    func testVerifiedSaveBaselineAndRedoRemainIndependent() throws {
        let session = try boundSession()
        defer { session.dispose() }
        try session.replaceText("saved")
        let prior = session.document
        XCTAssertTrue(session.reconcileSubmittedBaseline(documentID: prior.id,
            expectedBaselineByteCount: prior.baseline.bytes.count,
            expectedBaselineSHA256: SHA256.hash(data: prior.baseline.bytes).map { String(format: "%02x", $0) }.joined(),
            expectedSource: try XCTUnwrap(prior.source), submitted: try EditorTextCodec.decode(Data("saved".utf8)),
            committedFileIdentity: try ProjectFileIdentity(bytes: Data([3]))))
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.baseline.text, "saved")
        XCTAssertEqual(session.document.text, "before")
        XCTAssertTrue(session.document.isModified)
        XCTAssertTrue(session.canRedo)
        XCTAssertTrue(session.redo())
        XCTAssertFalse(session.document.isModified)
    }

    func testDirectNativeUndoManagerAndNestedGroupRespectFreezeAndDisposal() throws {
        let (session, host, text) = try mounted("before")
        defer { host.unbind(); session.dispose() }
        try session.replaceText("after")
        let manager = try XCTUnwrap(text.undoManager)
        XCTAssertEqual(manager.undoActionName, "Edit")
        XCTAssertNoThrow(try session.undoHistorySnapshot())
        session.suspendEditing(true)
        manager.undoNestedGroup()
        XCTAssertEqual(session.document.text, "after")
        session.suspendEditing(false)
        manager.undoNestedGroup()
        XCTAssertEqual(session.document.text, "before")
        XCTAssertEqual(manager.redoActionName, "Edit")
        manager.redo()
        XCTAssertEqual(session.document.text, "after")
        session.dispose(); manager.undo()
        XCTAssertEqual(session.document.text, "after")
    }

    func testTypedUndoPublicationRefusesReentrantEditsAndJoinsDisposal() throws {
        for closeDuringPublication in [false, true] {
            let (session, host, text) = try mounted("before")
            defer { host.unbind(); session.dispose() }
            try session.replaceText("after")
            let manager = try XCTUnwrap(text.undoManager)
            withObservationTracking { _ = session.document } onChange: {
                MainActor.assumeIsolated {
                    do {
                        try session.replaceText("unowned reentrant edit")
                        XCTFail("Replay publication admitted a reentrant edit")
                    } catch {
                        XCTAssertEqual(error as? NativeEditorError, .editingSuspended)
                    }
                    manager.redo()
                    if closeDuringPublication { session.dispose() }
                }
            }
            manager.undo()
            XCTAssertEqual(session.document.text, "before")
            XCTAssertEqual(session.isClosed, closeDuringPublication)
            if !closeDuringPublication {
                XCTAssertTrue(session.redo())
                XCTAssertEqual(session.document.text, "after")
            }
        }
    }

    func testNativePrivatePasteboardInsertionAndSelectionOnlyRevisionPreserveUndo() throws {
        let (session, host, text) = try mounted("old")
        defer { host.unbind(); session.dispose() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.declareTypes([.string], owner: nil)
        XCTAssertTrue(board.setString("e\u{301}\r\nnew", forType: .string))
        text.setSelectedRange(NSRange(location: 0, length: 3))
        XCTAssertTrue(text.readSelection(from: board, type: .string))
        let beforeSelection = session.recoveryRevision
        text.setSelectedRange(NSRange(location: 0, length: 2))
        XCTAssertGreaterThan(session.recoveryRevision, beforeSelection)
        XCTAssertNoThrow(try session.undoHistorySnapshot())
        XCTAssertEqual(Array(session.document.text.utf8), Array("e\u{301}\r\nnew".utf8))
        XCTAssertEqual(session.selectedRange, NSRange(location: 0, length: 2))
        XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, "old")
    }

    func testNativeFindSelectAllReplaceAllHasSingleUndo() throws {
        _ = NSApplication.shared
        let original = "cat\r\nkeep\rcat\ncat"
        let (session, host, text) = try mounted(original)
        host.frame = NSRect(x: 0, y: 0, width: 480, height: 320)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { host.unbind(); session.dispose(); window.close() }
        try XCTUnwrap(window.contentView).addSubview(host)
        XCTAssertTrue(session.showFind())
        let showReplace = NSMenuItem(title: "Replace", action: nil, keyEquivalent: "")
        showReplace.tag = NSTextFinder.Action.showReplaceInterface.rawValue
        text.performTextFinderAction(showReplace)
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        let bar = try XCTUnwrap(scroll.findBarView)
        let fields = descendants(bar).compactMap { $0 as? NSTextField }
        let find = try XCTUnwrap(fields.first { $0.placeholderString == "Find" })
        let replacement = try XCTUnwrap(fields.first { $0.placeholderString == "Replace" })
        find.selectText(nil); try XCTUnwrap(find.currentEditor()).insertText("cat")
        replacement.selectText(nil); try XCTUnwrap(replacement.currentEditor()).insertText("dog")
        let selectAll = NSMenuItem(title: "Select All Matches", action: nil, keyEquivalent: "")
        selectAll.tag = NSTextFinder.Action.selectAll.rawValue
        text.performTextFinderAction(selectAll)
        XCTAssertEqual(text.selectedRanges.count, 3)
        let selections = text.selectedRanges
        let replace = NSMenuItem(title: "Replace All", action: nil, keyEquivalent: "")
        replace.tag = NSTextFinder.Action.replaceAll.rawValue
        text.performTextFinderAction(replace)
        XCTAssertEqual(session.document.text, "dog\r\nkeep\rdog\ndog")
        let record = try session.undoHistorySnapshot()
        XCTAssertEqual(record.edits.count, 1)
        XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, original)
        XCTAssertEqual(try nativeText(host).selectedRanges, selections)
        XCTAssertFalse(session.canUndo)
        XCTAssertTrue(session.redo()); XCTAssertEqual(session.document.text, "dog\r\nkeep\rdog\ndog")
    }

    func testResponderUndoRedoOnlyNotifyCompletedReplay() throws {
        let (live, liveHost, liveText) = try mounted("before")
        defer { liveHost.unbind(); live.dispose() }
        try live.replaceText("after")
        for (session, text) in [(live, liveText)] {
            let manager = try XCTUnwrap(text.undoManager)
            let notices = HistoryNotices()
            let undoNotice = NotificationCenter.default.addObserver(forName: .NSUndoManagerDidUndoChange,
                object: manager, queue: nil) { _ in MainActor.assumeIsolated { notices.undo += 1 } }
            let redoNotice = NotificationCenter.default.addObserver(forName: .NSUndoManagerDidRedoChange,
                object: manager, queue: nil) { _ in MainActor.assumeIsolated { notices.redo += 1 } }
            defer {
                NotificationCenter.default.removeObserver(undoNotice)
                NotificationCenter.default.removeObserver(redoNotice)
            }
            session.suspendEditing(true)
            text.doCommand(by: NSSelectorFromString("undo:"))
            XCTAssertEqual(session.document.text, "after")
            XCTAssertEqual(notices.undo, 0)
            session.suspendEditing(false)
            XCTAssertTrue(session.beginNativeTextOperation())
            text.doCommand(by: NSSelectorFromString("undo:"))
            XCTAssertEqual(session.document.text, "after")
            XCTAssertEqual(notices.undo, 0)
            session.endNativeTextOperation()
            text.doCommand(by: NSSelectorFromString("undo:"))
            XCTAssertEqual(session.document.text, "before")
            XCTAssertEqual(notices.undo, 1)
            text.doCommand(by: NSSelectorFromString("undo:"))
            XCTAssertEqual(notices.undo, 1)
            text.doCommand(by: NSSelectorFromString("redo:"))
            XCTAssertEqual(session.document.text, "after")
            XCTAssertEqual(notices.redo, 1)
            text.doCommand(by: NSSelectorFromString("redo:"))
            XCTAssertEqual(notices.redo, 1)
            XCTAssertNoThrow(try session.undoHistorySnapshot())
        }
    }

    func testNativeMenuValidationAndResponderActionsUseTypedHistory() throws {
        _ = NSApplication.shared
        let (live, liveHost, liveText) = try mounted("")
        defer { liveHost.unbind(); live.dispose() }
        liveText.insertText("one", replacementRange: NSRange(location: 0, length: 0))
        liveText.insertText("two", replacementRange: NSRange(location: 3, length: 0))
        let saved = try live.undoHistorySnapshot()
        XCTAssertEqual(saved.edits.count, 2)
        for (session, host, text) in [(live, liveHost, liveText)] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            XCTAssertTrue(window.makeFirstResponder(text))
            let responder = try XCTUnwrap(window.firstResponder)
            let (menu, undo, redo) = try historyMenu(firstResponder: responder)
            let manager = try XCTUnwrap(text.undoManager)
            menu.update()
            XCTAssertTrue(undo.isEnabled, session.historyDiagnosticState); XCTAssertFalse(redo.isEnabled)
            XCTAssertEqual(undo.title, manager.undoMenuItemTitle)
            menu.performActionForItem(at: 0)
            XCTAssertEqual(session.document.text, "one", session.historyDiagnosticState)
            XCTAssertEqual(try session.undoHistorySnapshot().cursor, 1)
            menu.update()
            XCTAssertTrue(undo.isEnabled); XCTAssertTrue(redo.isEnabled)
            XCTAssertEqual(redo.title, manager.redoMenuItemTitle)
            XCTAssertTrue(responder.tryToPerform(try XCTUnwrap(undo.action), with: undo))
            XCTAssertEqual(session.document.text, "")
            menu.update()
            XCTAssertFalse(undo.isEnabled); XCTAssertTrue(redo.isEnabled)
            menu.performActionForItem(at: 1)
            XCTAssertEqual(session.document.text, "one")
            XCTAssertTrue(responder.tryToPerform(try XCTUnwrap(redo.action), with: redo))
            XCTAssertEqual(session.document.text, "onetwo")
            menu.update()
            XCTAssertTrue(undo.isEnabled); XCTAssertFalse(redo.isEnabled)
            let record = try session.undoHistorySnapshot()
            XCTAssertEqual(record.edits, saved.edits)
            XCTAssertEqual(record.cursor, 2)
            XCTAssertEqual(record.logicalCharge, saved.logicalCharge)
            XCTAssertFalse(manager.isUndoRegistrationEnabled)
            XCTAssertNotNil(session.prepareForClose(), session.historyDiagnosticState)
        }
    }

    func testNativeMenuActionsRefuseFrozenComposingOpenOperationAndDisposedEditors() throws {
        _ = NSApplication.shared
        let (session, host, text) = try mounted("before")
        defer { host.unbind(); session.dispose() }
        try session.replaceText("after")
        let window = historyWindow(host: host)
        defer { window.contentView = nil; window.close() }
        XCTAssertTrue(window.makeFirstResponder(text))
        let (menu, undo, redo) = try historyMenu(firstResponder: text)
        let undoAction = try XCTUnwrap(undo.action)
        let manager = try XCTUnwrap(text.undoManager)
        session.suspendEditing(true)
        menu.update()
        XCTAssertFalse(undo.isEnabled); XCTAssertFalse(redo.isEnabled)
        XCTAssertTrue(text.tryToPerform(undoAction, with: undo))
        XCTAssertEqual(session.document.text, "after")
        session.suspendEditing(false)
        XCTAssertTrue(session.beginNativeTextOperation())
        XCTAssertTrue(text.tryToPerform(undoAction, with: undo))
        XCTAssertEqual(session.document.text, "after")
        XCTAssertNil(session.prepareForClose())
        session.endNativeTextOperation()
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: 0, length: 5))
        menu.update()
        XCTAssertFalse(undo.isEnabled); XCTAssertFalse(redo.isEnabled)
        XCTAssertTrue(text.tryToPerform(undoAction, with: undo))
        XCTAssertTrue(text.hasMarkedText())
        XCTAssertEqual(session.document.text, "after")
        text.unmarkText()
        menu.update()
        XCTAssertTrue(undo.isEnabled, session.historyDiagnosticState)
        menu.performActionForItem(at: 0)
        XCTAssertEqual(session.document.text, "after")
        XCTAssertNoThrow(try session.undoHistorySnapshot())
        XCTAssertNotNil(session.prepareForClose(), session.historyDiagnosticState)
        session.dispose()
        menu.update()
        XCTAssertFalse(undo.isEnabled); XCTAssertFalse(redo.isEnabled)
        _ = text.tryToPerform(undoAction, with: undo)
        XCTAssertEqual(text.string, "after")
        XCTAssertFalse(manager.isUndoRegistrationEnabled)
    }

    func testPrivatePasteboardInsertionSettlesBeforeMenuUndoAndCloseAcrossRunLoopTurns() throws {
        _ = NSApplication.shared
        let actualFirst = "QA_RECOVERY_250\nalpha e\u{301} 👩‍💻\nline two must survive\n"
        for (first, second) in [("one", "two"), (actualFirst, "SECOND_EDIT_FOR_REDO\n")] {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let (session, host, text) = try mounted("")
            defer { host.unbind(); session.dispose() }
            let window = historyWindow(host: host)
            defer { window.contentView = nil; window.close() }
            XCTAssertTrue(window.makeFirstResponder(text))
            let (menu, undo, redo) = try historyMenu(firstResponder: text)
            for value in [first, second] {
                board.declareTypes([.string], owner: nil)
                XCTAssertTrue(board.setString(value, forType: .string))
                text.setSelectedRange(NSRange(location: (text.string as NSString).length, length: 0))
                XCTAssertTrue(text.readSelection(from: board, type: .string))
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertEqual(Array(session.document.text.utf8), Array((first + second).utf8))
            text.setSelectedRange(NSRange(location: 1, length: 2))
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            menu.update()
            XCTAssertTrue(undo.isEnabled, session.historyDiagnosticState)
            menu.performActionForItem(at: 0)
            XCTAssertEqual(Array(session.document.text.utf8), Array(first.utf8), session.historyDiagnosticState)
            menu.update()
            XCTAssertTrue(redo.isEnabled, session.historyDiagnosticState)
            menu.performActionForItem(at: 1)
            XCTAssertEqual(Array(session.document.text.utf8), Array((first + second).utf8), session.historyDiagnosticState)
            XCTAssertNotNil(session.prepareForClose(), session.historyDiagnosticState)
            XCTAssertEqual(try session.undoHistorySnapshot().edits.count, 2)
            XCTAssertFalse(try XCTUnwrap(text.undoManager).isUndoRegistrationEnabled)
        }
    }

    func testNativeReadOnlyMenuRefusesUndoRedo() throws {
        _ = NSApplication.shared
        let session = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data("preview".utf8))),
            mode: .readOnlySnapshot)
        let host = NativeEditorMountView(); host.bind(session)
        defer { host.unbind(); session.dispose() }
        let text = try nativeText(host)
        let window = historyWindow(host: host)
        defer { window.contentView = nil; window.close() }
        XCTAssertTrue(window.makeFirstResponder(text))
        let (menu, undo, redo) = try historyMenu(firstResponder: text)
        menu.update()
        XCTAssertFalse(text.allowsUndo)
        XCTAssertFalse(undo.isEnabled); XCTAssertFalse(redo.isEnabled)
        _ = text.tryToPerform(try XCTUnwrap(undo.action), with: undo)
        _ = text.tryToPerform(try XCTUnwrap(redo.action), with: redo)
        XCTAssertEqual(session.document.text, "preview")
        XCTAssertEqual(text.string, "preview")
        XCTAssertFalse(try XCTUnwrap(text.undoManager).isUndoRegistrationEnabled)
    }

    private func historyWindow(host: NativeEditorMountView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return window
    }

    private func historyMenu(firstResponder: NSResponder) throws -> (NSMenu, NSMenuItem, NSMenuItem) {
        let menu = NSMenu(title: "Edit")
        let undo = NSMenuItem(title: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        let redo = NSMenuItem(title: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "z")
        for item in [undo, redo] {
            let action = try XCTUnwrap(item.action)
            var target: NSResponder? = firstResponder
            while let candidate = target, !candidate.responds(to: action) { target = candidate.nextResponder }
            item.target = try XCTUnwrap(target, "No responder implements \(NSStringFromSelector(action))")
        }
        redo.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(undo); menu.addItem(redo)
        return (menu, undo, redo)
    }

    func testHistoryClearDuringReplayJoinsPublicationAndLeavesValidEmptyCursor() throws {
        let (session, host, text) = try mounted("before")
        defer { host.unbind(); session.dispose() }
        try session.replaceText("after")
        let manager = try XCTUnwrap(text.undoManager)
        withObservationTracking { _ = session.document } onChange: {
            MainActor.assumeIsolated {
                manager.removeAllActions()
                manager.redo()
                do {
                    _ = try session.undoHistorySnapshot()
                    XCTFail("Recovery capture admitted an in-progress replay")
                } catch {
                    XCTAssertEqual(error as? EditorRecoveryError, .invalid)
                }
            }
        }
        manager.undo()
        XCTAssertEqual(session.document.text, "before")
        let record = try session.undoHistorySnapshot()
        XCTAssertTrue(record.edits.isEmpty)
        XCTAssertEqual(record.cursor, 0)
        XCTAssertFalse(manager.canUndo); XCTAssertFalse(manager.canRedo)
        XCTAssertEqual(manager.undoActionName, ""); XCTAssertEqual(manager.redoActionName, "")
        manager.redo(); manager.undo()
        XCTAssertEqual(session.document.text, "before")
        try session.replaceText("next")
        XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, "before")
        XCTAssertNoThrow(try session.undoHistorySnapshot())
    }

    func testDeclinedReentrantNativeOperationCannotEndOuterOperationOrPermitClose() throws {
        let (session, host, text) = try mounted("before")
        defer { host.unbind(); session.dispose() }
        XCTAssertTrue(session.beginNativeTextOperation())
        try session.replaceText("after")
        session.suspendEditing(true)
        text.doCommand(by: NSSelectorFromString("moveLeft:"))
        let find = NSMenuItem(title: "Hide Find", action: nil, keyEquivalent: "")
        find.tag = NSTextFinder.Action.hideFindInterface.rawValue
        text.performTextFinderAction(find)
        text.performFindPanelAction(find)
        XCTAssertThrowsError(try session.undoHistorySnapshot())
        XCTAssertNil(session.prepareForClose())
        session.suspendEditing(false)
        XCTAssertThrowsError(try session.undoHistorySnapshot())
        text.setSelectedRange(NSRange(location: 1, length: 3))
        session.endNativeTextOperation()
        let record = try session.undoHistorySnapshot()
        XCTAssertNotNil(session.prepareForClose())
        XCTAssertEqual(record.edits.count, 1)
        XCTAssertEqual(try record.edits[0].afterSelection.ranges(in: "after"), [1..<4])
        XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, "before")
        XCTAssertTrue(session.redo()); XCTAssertEqual(session.selectedRange, NSRange(location: 1, length: 3))
        let manager = try XCTUnwrap(text.undoManager)
        manager.beginUndoGrouping()
        XCTAssertNil(session.prepareForClose())
        manager.endUndoGrouping()
        XCTAssertNotNil(session.prepareForClose())
    }

    func testGroupedHistoryResetRetainsWholePendingOperationAndValidCharge() throws {
        let initial = String(repeating: "a", count: 700_000)
        let final = String(repeating: "b", count: 600_000)
        let (session, host, _) = try mountedWithCarriedCharge(initial)
        defer { host.unbind(); session.dispose() }
        XCTAssertTrue(session.beginNativeTextOperation())
        try session.replaceText("x")
        XCTAssertEqual(session.logicalUndoBytes, 7_400_770)
        try session.replaceText(final)
        session.endNativeTextOperation()
        let record = try session.undoHistorySnapshot()
        XCTAssertEqual(record.edits.count, 1)
        XCTAssertEqual(record.logicalCharge, 2_600_256)
        XCTAssertTrue(session.statusMessage?.contains("Undo history was cleared") == true)
        XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, initial)
        XCTAssertFalse(session.canUndo)
        XCTAssertTrue(session.redo()); XCTAssertEqual(session.document.text, final)
        XCTAssertEqual(session.logicalUndoBytes, record.logicalCharge)
        XCTAssertNotNil(session.prepareForClose())
    }

    func testIMEHistoryResetRetainsPreCompositionOriginAndUndoGroup() throws {
        let initial = String(repeating: "a", count: 700_000)
        let final = String(repeating: "b", count: 600_000)
        for finalInsert in [false, true] {
            let (session, host, text) = try mountedWithCarriedCharge(initial)
            defer { host.unbind(); session.dispose() }
            text.setMarkedText("x", selectedRange: NSRange(location: 1, length: 0),
                replacementRange: NSRange(location: 0, length: 700_000))
            text.setMarkedText(final, selectedRange: NSRange(location: 600_000, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(session.statusMessage?.contains("Undo history was cleared") == true)
            XCTAssertThrowsError(try session.undoHistorySnapshot())
            XCTAssertNil(session.prepareForClose())
            XCTAssertTrue(session.statusMessage?.contains("Finish text composition") == true)
            if finalInsert { text.insertText(final, replacementRange: NSRange(location: NSNotFound, length: 0)) }
            else { text.unmarkText() }
            let record = try session.undoHistorySnapshot()
            XCTAssertEqual(record.edits.count, 1)
            XCTAssertGreaterThanOrEqual(record.logicalCharge, 2_600_256)
            XCTAssertLessThanOrEqual(record.logicalCharge, NativeEditorSession.maximumLogicalUndoBytes)
            XCTAssertTrue(session.statusMessage?.contains("Undo history was cleared") == true)
            XCTAssertTrue(session.undo()); XCTAssertEqual(session.document.text, initial)
            XCTAssertFalse(session.canUndo)
            XCTAssertTrue(session.redo()); XCTAssertEqual(session.document.text, final)
            XCTAssertNotNil(session.prepareForClose())
        }
    }

    func testAppKitRegistrationStaysDisabledAcrossTypingSelectionClearAndFreeze() throws {
        let (session, host, text) = try mounted("abc")
        defer { host.unbind(); session.dispose() }
        let manager = try XCTUnwrap(text.undoManager)
        XCTAssertFalse(manager.isUndoRegistrationEnabled)
        manager.disableUndoRegistration(); manager.disableUndoRegistration()
        manager.enableUndoRegistration(); manager.enableUndoRegistration()
        manager.enableUndoRegistration()
        XCTAssertFalse(manager.isUndoRegistrationEnabled)
        weak var retainedClosure: NativeRegistrationProbe?
        do {
            let probe = NativeRegistrationProbe()
            retainedClosure = probe
            manager.registerUndo(withTarget: text) { _ in probe.invoked = true }
        }
        XCTAssertNil(retainedClosure, "The adapter must not retain a native Undo closure")
        text.setSelectedRange(NSRange(location: 1, length: 1))
        text.insertText("XY", replacementRange: text.selectedRange())
        text.setSelectedRanges([NSValue(range: NSRange(location: 0, length: 1)),
                                NSValue(range: NSRange(location: 3, length: 1))], affinity: .upstream, stillSelecting: false)
        XCTAssertEqual(session.document.text, "aXYc")
        let record = try session.undoHistorySnapshot()
        XCTAssertEqual(record.edits.count, 1)
        XCTAssertFalse(manager.isUndoRegistrationEnabled)
        manager.undo(); XCTAssertEqual(session.document.text, "abc")
        manager.redo(); XCTAssertEqual(session.document.text, "aXYc")
        session.suspendEditing(true)
        text.insertText("blocked", replacementRange: NSRange(location: 0, length: 4))
        manager.undo()
        XCTAssertEqual(session.document.text, "aXYc")
        XCTAssertFalse(manager.isUndoRegistrationEnabled)
        XCTAssertNoThrow(try session.undoHistorySnapshot())
        session.suspendEditing(false)
        manager.removeAllActions()
        XCTAssertFalse(manager.isUndoRegistrationEnabled)
        XCTAssertTrue(try session.undoHistorySnapshot().edits.isEmpty)
        text.setSelectedRange(NSRange(location: 4, length: 0))
        text.insertText("!", replacementRange: text.selectedRange())
        XCTAssertEqual(session.document.text, "aXYc!")
        XCTAssertEqual(try session.undoHistorySnapshot().edits.count, 1)
        XCTAssertTrue(session.beginNativeTextOperation())
        XCTAssertThrowsError(try session.undoHistorySnapshot())
        session.endNativeTextOperation()
        manager.undo(); XCTAssertEqual(session.document.text, "aXYc")
        XCTAssertFalse(manager.canUndo)
        manager.redo(); XCTAssertEqual(session.document.text, "aXYc!")
        XCTAssertFalse(manager.isUndoRegistrationEnabled)
        session.dispose()
        XCTAssertFalse(manager.isUndoRegistrationEnabled)
    }

    func testVerifiedBaselineRefreshProofAcceptsOnlyExactBaselineAdvance() throws {
        let session = try boundSession()
        defer { session.dispose() }
        try session.replaceText("after")
        let before = session.recoveryRevision
        XCTAssertFalse(session.permitsVerifiedBaselineRefresh(from: before))
        XCTAssertTrue(try reconcileFixtureBaseline(session))
        XCTAssertEqual(session.recoveryRevision, before + 1)
        XCTAssertTrue(session.permitsVerifiedBaselineRefresh(from: before))
        XCTAssertFalse(session.permitsVerifiedBaselineRefresh(from: before - 1))
        XCTAssertFalse(session.permitsVerifiedBaselineRefresh(from: session.recoveryRevision))
        XCTAssertTrue(try reconcileFixtureBaseline(session, identityByte: 4))
        XCTAssertFalse(session.permitsVerifiedBaselineRefresh(from: before))
    }

    func testSelectionAndUndoABABeforeOrAfterSaveInvalidateOldBaselineRefreshProof() throws {
        for mutateBeforeSave in [false, true] {
            for undoABA in [false, true] {
                let session = try boundSession()
                defer { session.dispose() }
                try session.replaceText("after")
                let before = session.recoveryRevision
                if !mutateBeforeSave {
                    XCTAssertTrue(try reconcileFixtureBaseline(session))
                    XCTAssertTrue(session.permitsVerifiedBaselineRefresh(from: before))
                }
                if undoABA {
                    XCTAssertTrue(session.undo()); XCTAssertTrue(session.redo())
                    XCTAssertEqual(session.document.text, "after")
                } else {
                    try session.select(range: NSRange(location: 1, length: 0))
                }
                if mutateBeforeSave { XCTAssertTrue(try reconcileFixtureBaseline(session)) }
                XCTAssertFalse(session.permitsVerifiedBaselineRefresh(from: before))
            }
        }
    }

    func testSelectionOrHistoryChangesDuringBaselinePublicationCannotBeAbsorbedIntoProof() throws {
        for publication in 0..<2 {
            for clearHistory in [false, true] {
                let session = try boundSession()
                defer { session.dispose() }
                try session.replaceText("after")
                let before = session.recoveryRevision
                let manager = try XCTUnwrap(session.nativeUndoManager)
                let callback = RecoveryCallbackProbe()
                let mutate: @Sendable () -> Void = {
                    MainActor.assumeIsolated {
                        callback.calls += 1
                        guard !callback.didMutate else { return }
                        callback.didMutate = true
                        XCTAssertFalse(session.permitsVerifiedBaselineRefresh(from: before))
                        if clearHistory { manager.removeAllActions() }
                        else {
                            do { try session.select(range: NSRange(location: 1, length: 0)) }
                            catch { XCTFail("Could not exercise reentrant selection: \(error)") }
                        }
                    }
                }
                if publication == 0 { withObservationTracking { _ = session.document } onChange: { mutate() } }
                else { withObservationTracking { _ = session.recoveryRevision } onChange: { mutate() } }
                XCTAssertTrue(try reconcileFixtureBaseline(session))
                XCTAssertTrue(callback.didMutate)
                XCTAssertFalse(session.permitsVerifiedBaselineRefresh(from: before))
                XCTAssertEqual(session.document.baseline.text, "after")
                if clearHistory {
                    XCTAssertTrue(try session.undoHistorySnapshot().edits.isEmpty)
                } else {
                    XCTAssertEqual(session.selectedRange, NSRange(location: 1, length: 0))
                }
            }
        }
    }

    func testRedundantSelectionAndEmptyClearDoNotRepublishRecoveryInsideObservation() throws {
        for clearHistory in [false, true] {
            let (session, host, text) = try mounted("abc")
            defer { host.unbind(); session.dispose() }
            let manager = try XCTUnwrap(text.undoManager)
            if clearHistory { try session.replaceText("after") }
            let callback = RecoveryCallbackProbe()
            withObservationTracking { _ = session.recoveryRevision } onChange: {
                MainActor.assumeIsolated {
                    callback.calls += 1
                    guard !callback.didMutate else { return }
                    callback.didMutate = true
                    if clearHistory { manager.removeAllActions() }
                    else {
                        do { try session.select(range: NSRange(location: 1, length: 0)) }
                        catch { XCTFail("Could not repeat selection: \(error)") }
                    }
                }
            }
            let before = session.recoveryRevision
            if clearHistory { manager.removeAllActions() }
            else { try session.select(range: NSRange(location: 1, length: 0)) }
            XCTAssertTrue(callback.didMutate)
            XCTAssertEqual(callback.calls, 1, "An exact no-op must not recursively publish recovery")
            XCTAssertEqual(session.recoveryRevision, before + 1)
            let settled = session.recoveryRevision
            if clearHistory { manager.removeAllActions() }
            else { try session.select(range: NSRange(location: 1, length: 0)) }
            XCTAssertEqual(session.recoveryRevision, settled)
            XCTAssertNoThrow(try session.undoHistorySnapshot())
        }
    }

    func testSelectionNoOpChecksFullSelectionAffinityAndExistingAdmission() throws {
        let (session, host, text) = try mounted("abcde")
        defer { host.unbind(); session.dispose() }
        let first = NSRange(location: 0, length: 1)
        text.setSelectedRanges([NSValue(range: first), NSValue(range: NSRange(location: 4, length: 1))],
            affinity: .downstream, stillSelecting: false)
        let beforeCollapse = session.recoveryRevision
        try session.select(range: first)
        XCTAssertEqual(text.selectedRanges, [NSValue(range: first)])
        XCTAssertGreaterThan(session.recoveryRevision, beforeCollapse)
        text.setSelectedRanges([NSValue(range: first)], affinity: .downstream, stillSelecting: false)
        let beforeAffinity = session.recoveryRevision
        try session.select(range: first)
        XCTAssertEqual(text.selectionAffinity, .upstream)
        XCTAssertGreaterThan(session.recoveryRevision, beforeAffinity)
        text.selectionGranularity = .selectByWord
        let beforeGranularity = session.recoveryRevision
        try session.select(range: first)
        XCTAssertEqual(text.selectionGranularity, .selectByCharacter)
        XCTAssertGreaterThan(session.recoveryRevision, beforeGranularity)
        let settled = session.recoveryRevision
        try session.select(range: first)
        XCTAssertEqual(session.recoveryRevision, settled)
        XCTAssertThrowsError(try session.select(range: NSRange(location: NSNotFound, length: 0)))
        XCTAssertTrue(session.beginNativeTextOperation())
        try session.select(range: first)
        XCTAssertThrowsError(try session.undoHistorySnapshot())
        session.endNativeTextOperation()
        XCTAssertNoThrow(try session.undoHistorySnapshot())
        session.dispose()
        XCTAssertThrowsError(try session.select(range: first)) {
            XCTAssertEqual($0 as? NativeEditorError, .closed)
        }
    }

    @MainActor private final class RecoveryCallbackProbe {
        var calls = 0
        var didMutate = false
    }

    private func reconcileFixtureBaseline(_ session: NativeEditorSession, identityByte: UInt8 = 3) throws -> Bool {
        let prior = session.document
        return try session.reconcileSubmittedBaseline(documentID: prior.id,
            expectedBaselineByteCount: prior.baseline.bytes.count,
            expectedBaselineSHA256: SHA256.hash(data: prior.baseline.bytes).map { String(format: "%02x", $0) }.joined(),
            expectedSource: XCTUnwrap(prior.source), submitted: EditorTextCodec.decode(Data(prior.text.utf8)),
            committedFileIdentity: ProjectFileIdentity(bytes: Data([identityByte])))
    }

    @MainActor private final class NativeRegistrationProbe {
        var invoked = false
    }

    @MainActor private final class HistoryNotices {
        var undo = 0
        var redo = 0
    }

    private func mountedWithCarriedCharge(_ value: String) throws -> (NativeEditorSession, NativeEditorMountView, NSTextView) {
        let session = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(value.utf8))))
        try session.replaceText(String(repeating: "z", count: 800_000))
        try session.replaceText(value)
        try session.select(range: NSRange(location: 0, length: 0))
        XCTAssertEqual(session.logicalUndoBytes, 6_000_512)
        let host = NativeEditorMountView(); host.bind(session)
        do { return (session, host, try nativeText(host)) }
        catch { host.unbind(); session.dispose(); throw error }
    }

    private func mounted(_ value: String) throws -> (NativeEditorSession, NativeEditorMountView, NSTextView) {
        let session = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(value.utf8))))
        let host = NativeEditorMountView(); host.bind(session)
        do { return (session, host, try nativeText(host)) }
        catch { host.unbind(); session.dispose(); throw error }
    }
    private func boundSession() throws -> NativeEditorSession {
        // Supplied synthetic identity only; this fixture has no filesystem writer.
        let source = try EditorSourceBinding(profileID: LocalProfileID(), windowID: UUID(), paneID: UUID(),
            grantID: ProjectGrantID(), grantRevision: 1, authorityEpoch: UUID(),
            rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("fixture.swift".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([2])))
        return NativeEditorSession(document: EditorDocument(source: source, baseline: try EditorTextCodec.decode(Data("before".utf8))))
    }
    private func nativeText(_ host: NativeEditorMountView) throws -> NSTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NSTextView)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
