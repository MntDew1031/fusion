import AppKit
import ApplicationServices
import Darwin
import FusionCore
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

/// Real SwiftUI sheets in test-owned AppKit windows, not a fabricated delegate
/// veto. This does not reproduce the full production WindowGroup delegate.
@MainActor final class WorkspaceLossPresenterLifecycleTests: XCTestCase {
    private static var didFinishLaunching = false
    private var previousPolicy: NSApplication.ActivationPolicy?

    override func setUp() {
        super.setUp()
        guard isHostedAppKitEvidenceChild(self) else { return }
        _ = NSApplication.shared
        previousPolicy = NSApp.activationPolicy()
        let regular = previousPolicy == .regular || NSApp.setActivationPolicy(.regular)
        XCTAssertTrue(regular, "Hosted sheet fixture requires its own regular test application")
        if regular && !Self.didFinishLaunching {
            NSApp.finishLaunching()
            Self.didFinishLaunching = true
        }
        if regular { NSApp.activate(ignoringOtherApps: true) }
    }

    override func tearDown() {
        if let previousPolicy, previousPolicy != NSApp.activationPolicy() {
            XCTAssertTrue(NSApp.setActivationPolicy(previousPolicy))
        }
        previousPolicy = nil
        // XCTest writes its exact-case receipt to stderr. Flush fixture stdout
        // first so buffered diagnostics cannot tear the receipt line in two.
        fflush(stdout)
        super.tearDown()
    }

    func testDirtyEditorTabAndWindowOfferSaveDontSaveAndCancel() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        for tabClose in [true, false] {
            let fixture = try await SheetCloseFixture.make()
            addTeardownBlock { await fixture.close() }
            let first = fixture.first
            first.workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
            first.workspace.add(.code)
            let paneID = first.workspace.layout.focusedPaneID
            let buffer = try XCTUnwrap(first.workspace.projects).editors.createUntitledDraft(paneID: paneID)
            try buffer.session.replaceText("Unsaved synthetic editor text")
            if tabClose {
                first.workspace.requestTabClose(paneID: paneID, bufferID: buffer.id)
                try await eventually("Tab close did not present its sheet") { first.window.attachedSheet?.isVisible == true }
            } else { try await showConfirmation(first) }
            for title in ["Save", "Don't Save", "Cancel"] {
                XCTAssertNotNil(try ownSheetButton(title, windowTitle: first.window.title), "Missing \(title) for \(tabClose ? "tab" : "window") close")
            }
            try await pressSheetButton("Cancel", in: first.window)
            try await eventually("Cancel did not dismiss") { first.workspace.pendingChange == nil && first.window.attachedSheet == nil }
            XCTAssertEqual(buffer.document.text, "Unsaved synthetic editor text")
            XCTAssertFalse(buffer.session.isClosed)
            await fixture.close()
        }
    }

    func testActualSaveButtonWaitsForSheetDetachmentAndCancelledPickerKeepsEditorOpen() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        for tabClose in [true, false] {
            for cancelled in [false, true] {
                let fixture = try await SheetCloseFixture.make()
                addTeardownBlock { await fixture.close() }
                let first = fixture.first
                first.workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
                first.workspace.add(.code)
                let paneID = first.workspace.layout.focusedPaneID
                let chooser = try SheetEditorSaveChooser(window: first.window, cancelled: cancelled)
                addTeardownBlock { try? FileManager.default.removeItem(at: chooser.root) }
                let writer = SheetEditorSaveWriter()
                let pane = try XCTUnwrap(first.workspace.projects?.editors.pane(paneID: paneID))
                let buffer = try pane.insert(EditorDocument(baseline: EditorTextCodec.decode(Data())),
                    displayName: "Unsaved synthetic file", copyExport: EditedCopyExportStore(chooser: chooser, writer: writer))
                try buffer.session.replaceText("Synthetic Save handoff text")
                if tabClose {
                    first.workspace.requestTabClose(paneID: paneID, bufferID: buffer.id)
                    try await eventually("Tab close did not present its sheet") { first.window.attachedSheet?.isVisible == true }
                } else { try await showConfirmation(first) }
                try await pressSheetButton("Save", in: first.window)
                try await eventually("Save button did not reach the chooser after sheet detachment") {
                    chooser.calls == 1 && !first.workspace.isSavingUnsavedEditors && first.window.attachedSheet == nil
                }
                XCTAssertTrue(chooser.wasDetached)
                let writes = await writer.calls
                if cancelled {
                    XCTAssertTrue(writes.isEmpty)
                    XCTAssertFalse(buffer.session.isClosed)
                    XCTAssertFalse(first.workspace.isClosed)
                    XCTAssertTrue(first.window.isVisible)
                    XCTAssertNil(first.workspace.pendingChange)
                    XCTAssertEqual(buffer.document.text, "Synthetic Save handoff text")
                    XCTAssertTrue(buffer.session.undo())
                } else {
                    XCTAssertEqual(writes, [Data("Synthetic Save handoff text".utf8)])
                    try await eventually("Saved editor was not closed") { buffer.session.isClosed }
                    if tabClose { XCTAssertFalse(first.workspace.isClosed) }
                    else {
                        try await eventually("Saved workspace was not closed through AppKit") {
                            first.workspace.isClosed && first.closeCount == 1 && !first.window.isVisible
                        }
                    }
                }
                assertSiblingUnchanged(fixture.second)
                await fixture.close()
            }
        }
    }

    func testActualSheetConfirmationClosesOnlyOriginatingWindowAndPreservesDraft() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first, sibling = fixture.second
        try await showConfirmation(first)
        let intent = try XCTUnwrap(first.workspace.pendingChange)
        if case .window = intent.action {} else { XCTFail("Expected native window intent"); return }
        XCTAssertTrue(intent.snapshot.hasUnsavedChanges)
        XCTAssertEqual(first.closeCount, 0)

        do {
            try await pressSheetButton("Close and Continue", in: first.window)
            try await eventually("The actual confirmation sheet did not dismiss") {
                first.workspace.pendingChange == nil && first.window.attachedSheet == nil
            }
            first.reportCloseState(stage: "confirmation-sheet-detached")
            // A dismissed prompt alone is not completion. Do not manually retry,
            // end the sheet, or call the store's confirmation method here.
            try await eventually("Sheet dismissed, but native window close never completed") {
                first.closeCount == 1 && first.workspace.isClosed && !first.window.isVisible
            }
        } catch {
            first.reportCloseState(stage: "confirmation-failed-origin")
            sibling.reportCloseState(stage: "confirmation-failed-sibling")
            throw error
        }
        let close = try XCTUnwrap(first.closeTask)
        let outcome = await close.value
        XCTAssertFalse(outcome.cleanupWarning)
        XCTAssertNil(first.workspace.errorMessage)
        XCTAssertFalse(first.workspace.isInputFrozen)
        XCTAssertEqual(first.closeCount, 1)
        let stored = await fixture.storage.load()
        let saved = try XCTUnwrap(stored)
        let scene = try XCTUnwrap(saved.scenes.first { $0.sceneID == first.session.sceneID })
        let draft = try XCTUnwrap(scene.composerDrafts.first { $0.paneID == first.paneID })
        XCTAssertTrue(draft.text.utf8.elementsEqual(first.text.utf8))
        assertSiblingUnchanged(sibling)
    }

    func testActualSheetCancelKeepsBothWindowsAndDrafts() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first
        try await showConfirmation(first)
        try await pressSheetButton("Cancel", in: first.window)
        try await eventually("Cancelled sheet did not dismiss") {
            first.workspace.pendingChange == nil && first.window.attachedSheet == nil
        }
        assertSiblingUnchanged(first)
        assertSiblingUnchanged(fixture.second)
        XCTAssertNil(first.workspace.errorMessage)
    }

    func testActualSheetConfirmationRejectsChangedDraftSnapshot() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first
        try await showConfirmation(first)
        let originalID = try XCTUnwrap(first.workspace.pendingChange?.id)
        let newerText = "Synthetic newer draft e\u{301} 👩‍💻 must remain open"
        // The supported draft setter changes the snapshot while the real sheet
        // is visible. Consent still comes only from the actual sheet button.
        first.workspace.drafts[first.paneID] = newerText
        XCTAssertEqual(first.workspace.drafts[first.paneID], newerText)
        XCTAssertEqual(first.workspace.pendingChange?.id, originalID)
        XCTAssertTrue(first.window.attachedSheet?.isVisible == true)
        try await pressSheetButton("Close and Continue", in: first.window)
        try await eventually("Stale confirmation sheet did not dismiss") {
            first.workspace.pendingChange == nil && first.window.attachedSheet == nil
        }
        first.reportCloseState(stage: "stale-snapshot-dismissed")
        XCTAssertEqual(first.closeCount, 0)
        XCTAssertFalse(first.workspace.isClosed)
        XCTAssertFalse(first.workspace.isInputFrozen)
        XCTAssertTrue(first.window.isVisible)
        XCTAssertEqual(first.workspace.errorMessage, "Work changed after the confirmation opened. Review it and try again.")
        XCTAssertTrue((first.workspace.drafts[first.paneID] ?? "").utf8.elementsEqual(newerText.utf8))
        assertSiblingUnchanged(fixture.second)
    }

    func testActualSheetCancellationDoesNotApproveNextCloseIntent() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first
        try await showConfirmation(first)
        let cancelledID = try XCTUnwrap(first.workspace.pendingChange?.id)
        try await pressSheetButton("Cancel", in: first.window)
        try await eventually("First cancelled sheet did not dismiss") {
            first.workspace.pendingChange == nil && first.window.attachedSheet == nil
        }
        assertSiblingUnchanged(first)

        try await showConfirmation(first)
        let nextID = try XCTUnwrap(first.workspace.pendingChange?.id)
        XCTAssertNotEqual(nextID, cancelledID)
        XCTAssertEqual(first.closeCount, 0)
        XCTAssertFalse(first.workspace.isClosed)
        XCTAssertFalse(first.workspace.isInputFrozen)
        XCTAssertEqual(first.workspace.drafts[first.paneID], first.text)
        XCTAssertNil(first.workspace.errorMessage)
        // A new confirmation must remain an actual user decision. Cancellation
        // and its onDismiss never authorize this later ID.
        try await pressSheetButton("Cancel", in: first.window)
        try await eventually("Second cancelled sheet did not dismiss") {
            first.workspace.pendingChange == nil && first.window.attachedSheet == nil
        }
        assertSiblingUnchanged(first)
        assertSiblingUnchanged(fixture.second)
        XCTAssertNil(first.workspace.errorMessage)
    }

    func testReceiptIgnoresForeignEndAndRejectsSpuriousOriginEnd() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first
        try await showConfirmation(first)
        let id = try XCTUnwrap(first.workspace.pendingChange?.id)
        // Receipt-level negative only: direct arming is not GUI consent. A
        // posted notification must never turn an attached sheet into approval.
        XCTAssertTrue(first.workspace.armNativeWindowCloseConfirmation(id: id))
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: fixture.second.window)
        await assertNoCloseDuringReceiptDelivery(first)
        XCTAssertEqual(first.workspace.pendingChange?.id, id)
        XCTAssertNotNil(first.window.attachedSheet)
        XCTAssertNil(first.workspace.errorMessage)
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: first.window)
        try await eventually("Spurious origin end was not rejected") {
            first.workspace.pendingChange == nil && first.workspace.errorMessage != nil
        }
        await assertNoCloseDuringReceiptDelivery(first)
        XCTAssertEqual(first.workspace.errorMessage, "Work changed while closing. Review it and try again.")
        XCTAssertEqual(first.window.performCloseCount, 1)
        assertSiblingUnchanged(first)
        assertSiblingUnchanged(fixture.second)
    }

    func testActualSheetEndCancellationPrecedesQueuedConfirmation() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first
        try await showConfirmation(first)
        let id = try XCTUnwrap(first.workspace.pendingChange?.id)
        let intervention = SheetEndIntervention(window: first.window) {
            XCTAssertEqual(first.workspace.pendingChange?.id, id)
            first.workspace.cancelPendingChange(id: id)
        }
        defer { intervention.stop() }
        try await pressSheetButton("Close and Continue", in: first.window)
        try await eventually("Actual sheet end cancellation did not run") { intervention.count == 1 }
        await assertNoCloseDuringReceiptDelivery(first)
        XCTAssertNil(first.window.attachedSheet)
        XCTAssertEqual(first.window.performCloseCount, 1)
        assertSiblingUnchanged(first)
        assertSiblingUnchanged(fixture.second)
        XCTAssertNil(first.workspace.errorMessage)
    }

    func testActualSheetEndOldReceiptCannotApproveReplacementIntent() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first
        try await showConfirmation(first)
        let oldID = try XCTUnwrap(first.workspace.pendingChange?.id)
        var replacementID: UUID?
        let intervention = SheetEndIntervention(window: first.window) {
            XCTAssertEqual(first.workspace.pendingChange?.id, oldID)
            first.workspace.cancelPendingChange(id: oldID)
            guard let attachment = first.latestAttachment else {
                XCTFail("Replacement store request requires the current native attachment")
                return
            }
            XCTAssertTrue(attachment.isCurrent())
            XCTAssertTrue(attachment.currentWindow() === first.window)
            // The old consent and native end are real. This replacement is a
            // store-level request to test stale queued-receipt isolation, not a
            // second AppKit close or GUI consent on the native end-sheet stack.
            // The canonical admission path creates its UUID, snapshot and lease.
            XCTAssertFalse(first.requestClose(attachment), "Replacement requires its own review")
            replacementID = first.workspace.pendingChange?.id
            XCTAssertNotNil(replacementID)
            XCTAssertNotEqual(replacementID, oldID)
            XCTAssertEqual(first.workspace.pendingChange?.snapshot.hasUnsavedChanges, true)
            XCTAssertEqual(first.workspace.pendingChange?.nativeWindowLeaseID, attachment.ownerLeaseID)
            if let replacement = first.workspace.pendingChange, case .window = replacement.action {} else {
                XCTFail("Replacement must remain a pending native window intent")
            }
        }
        defer { intervention.stop() }
        try await pressSheetButton("Close and Continue", in: first.window)
        try await eventually("Actual sheet end replacement did not run") { intervention.count == 1 }
        let newID = try XCTUnwrap(replacementID)
        XCTAssertNotEqual(newID, oldID)
        await assertNoCloseDuringReceiptDelivery(first)
        XCTAssertEqual(first.workspace.pendingChange?.id, newID)
        XCTAssertEqual(first.workspace.drafts[first.paneID], first.text)
        XCTAssertFalse(first.workspace.isInputFrozen)
        XCTAssertNil(first.workspace.errorMessage)
        try await eventually("Replacement intent did not present its own sheet") {
            first.window.attachedSheet?.sheetParent === first.window
        }
        try await pressSheetButton("Cancel", in: first.window)
        try await eventually("Replacement sheet did not cancel") {
            first.workspace.pendingChange == nil && first.window.attachedSheet == nil
        }
        assertSiblingUnchanged(first)
        assertSiblingUnchanged(fixture.second)
    }

    func testActualSheetEndReceiptRejectsWindowTransfer() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        try await actualSheetEndAttachmentChange(.windowTransfer)
    }

    func testActualSheetEndReceiptRejectsOwnerABA() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        try await actualSheetEndAttachmentChange(.ownerABA)
    }

    func testActualSheetEndReceiptAllowsSameLeaseObserverReconstruction() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        try await actualSheetEndAttachmentChange(.sameOwner)
    }

    private enum ReceiptAttachmentChange { case windowTransfer, ownerABA, sameOwner }

    private func actualSheetEndAttachmentChange(_ change: ReceiptAttachmentChange) async throws {
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first
        try await showConfirmation(first)
        let origin = try XCTUnwrap(first.latestAttachment)
        let otherOwner = NSObject()
        let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                   styleMask: [.titled, .closable], backing: .buffered, defer: true)
        otherWindow.isReleasedWhenClosed = false
        otherWindow.contentView = NSView()
        defer { otherWindow.close() }
        var observers: [NativeProjectWindowLifecycle.ObserverView] = []
        let intervention = SheetEndIntervention(window: first.window) {
            XCTAssertNotNil(first.workspace.pendingChange)
            switch change {
            case .windowTransfer:
                observers.append(first.mountObserver(in: otherWindow))
            case .ownerABA:
                observers.append(first.mountObserver(in: first.window, ownerID: ObjectIdentifier(otherOwner)))
                observers.append(first.mountObserver(in: first.window))
            case .sameOwner:
                observers.append(first.mountObserver(in: first.window))
            }
        }
        defer { intervention.stop(); observers.forEach { $0.removeFromSuperview() } }
        try await pressSheetButton("Close and Continue", in: first.window)
        try await eventually("Native end attachment intervention did not run") { intervention.count == 1 }
        let current = try XCTUnwrap(first.latestAttachment)
        if change == .windowTransfer {
            // A different proxy does not retire the old proxy's local lease;
            // the store's current attachment must reject that old receipt.
            XCTAssertTrue(origin.isCurrent())
        } else {
            XCTAssertFalse(origin.isCurrent())
        }
        if change == .sameOwner {
            XCTAssertEqual(current.ownerLeaseID, origin.ownerLeaseID)
            try await eventually("Same-lease reconstruction lost the actual confirmed close") {
                first.closeCount == 1 && first.workspace.isClosed && !first.window.isVisible
            }
            let closing = try XCTUnwrap(first.closeTask)
            let outcome = await closing.value
            XCTAssertFalse(outcome.cleanupWarning)
            let stored = await fixture.storage.load()
            let saved = try XCTUnwrap(stored)
            let scene = try XCTUnwrap(saved.scenes.first { $0.sceneID == first.session.sceneID })
            let draft = try XCTUnwrap(scene.composerDrafts.first { $0.paneID == first.paneID })
            XCTAssertTrue(draft.text.utf8.elementsEqual(first.text.utf8))
            XCTAssertEqual(first.closeCount, 1)
        } else {
            XCTAssertNotEqual(current.ownerLeaseID, origin.ownerLeaseID)
            XCTAssertTrue(current.isCurrent())
            await assertNoCloseDuringReceiptDelivery(first)
            XCTAssertEqual(first.window.performCloseCount, 1)
            XCTAssertTrue(first.workspace.nativeCloseIsProtected())
            assertSiblingUnchanged(first)
        }
        assertSiblingUnchanged(fixture.second)
    }

    func testReceiptCancellationReentrantBindRetainsNewestAttachment() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = try await SheetCloseFixture.make()
        addTeardownBlock { await fixture.close() }
        let first = fixture.first
        try await showConfirmation(first)
        let originalID = try XCTUnwrap(first.workspace.pendingChange?.id)
        let origin = try XCTUnwrap(first.latestAttachment)
        XCTAssertTrue(first.workspace.armNativeWindowCloseConfirmation(id: originalID))
        // Receipt-level negative: real pending intent and real attached sheet,
        // but no claim that direct arming represents a user's confirmation.
        let otherOwner = NSObject()
        NativeWindowCloseProxy.install(in: first.window, order: UInt64.max - 2,
            ownerID: ObjectIdentifier(otherOwner), onShouldClose: { _ in
                XCTFail("Intervening owner must not receive a close"); return false
            }, onClose: {})
        var incoming: NativeWindowCloseAttachment?, newest: NativeWindowCloseAttachment?
        NativeWindowCloseProxy.install(in: first.window, order: UInt64.max - 1,
            ownerID: ObjectIdentifier(first.workspace), onShouldClose: first.requestClose,
            onClose: first.didClose, onAttach: { incoming = $0 })
        let pendingBind = try XCTUnwrap(incoming)
        XCTAssertNotEqual(origin.ownerLeaseID, pendingBind.ownerLeaseID)
        var reentries = 0
        withObservationTracking { _ = first.workspace.pendingChange } onChange: {
            MainActor.assumeIsolated {
                reentries += 1
                NativeWindowCloseProxy.install(in: first.window, order: UInt64.max,
                    ownerID: ObjectIdentifier(first.workspace), onShouldClose: first.requestClose,
                    onClose: first.didClose, onAttach: {
                        newest = $0
                        first.workspace.bindNativeWindowCloseAttachment($0)
                    })
            }
        }
        first.workspace.bindNativeWindowCloseAttachment(pendingBind)
        let current = try XCTUnwrap(newest)
        XCTAssertEqual(reentries, 1)
        XCTAssertEqual(current.ownerLeaseID, pendingBind.ownerLeaseID)
        XCTAssertTrue(current.isCurrent())
        XCTAssertFalse(pendingBind.isCurrent())
        XCTAssertTrue(first.workspace.nativeCloseIsProtected(), "Outer stale bind must not overwrite the reentrant current attachment")
        XCTAssertNil(first.workspace.pendingChange)
        XCTAssertEqual(first.workspace.drafts[first.paneID], first.text)
        try await eventually("Cancelled receipt sheet did not dismiss") { first.window.attachedSheet == nil }
        first.window.performClose(nil)
        let nextID = try XCTUnwrap(first.workspace.pendingChange?.id,
                                  "A new native close must remain admissible through the newest attachment")
        XCTAssertNotEqual(nextID, originalID)
        XCTAssertEqual(first.closeCount, 0)
        XCTAssertFalse(first.workspace.isClosed)
        XCTAssertFalse(first.workspace.isInputFrozen)
        assertSiblingUnchanged(fixture.second)
    }

    private func assertNoCloseDuringReceiptDelivery(_ fixture: SheetCloseWindow) async {
        let unexpected = expectation(description: "Receipt must not close this window")
        unexpected.isInverted = true
        fixture.closeObserved = { unexpected.fulfill() }
        defer { fixture.closeObserved = nil }
        // A bounded negative observation, not an assertion that Task.yield
        // establishes execution order. The synchronous native-end hook provides
        // the ordering between cancellation/rebinding and the queued receipt.
        await fulfillment(of: [unexpected], timeout: 0.2)
        XCTAssertEqual(fixture.closeCount, 0)
        XCTAssertFalse(fixture.workspace.isClosed)
        XCTAssertTrue(fixture.window.isVisible)
    }

    private func assertSiblingUnchanged(_ fixture: SheetCloseWindow,
                                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(fixture.closeCount, 0, file: file, line: line)
        XCTAssertFalse(fixture.workspace.isClosed, file: file, line: line)
        XCTAssertFalse(fixture.workspace.isInputFrozen, file: file, line: line)
        XCTAssertTrue(fixture.window.isVisible, file: file, line: line)
        XCTAssertNil(fixture.workspace.pendingChange, file: file, line: line)
        XCTAssertEqual(fixture.workspace.drafts[fixture.paneID], fixture.text, file: file, line: line)
    }

    private func showConfirmation(_ fixture: SheetCloseWindow) async throws {
        // AXPress targets this exact sheet; active/key is diagnostic, not a keyboard assertion.
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        fixture.window.makeKeyAndOrderFront(nil)
        reportReadiness(fixture, stage: "after-host-activation")
        do {
            try await eventually("Hosted window did not mount its protected native attachment") {
                fixture.window.isVisible && fixture.workspace.nativeCloseIsProtected()
                    && (fixture.window.delegate as? NativeWindowCloseProxy)?.isInstalled == true
                    && fixture.window.contentView.map(hasObserver) == true
            }
        } catch {
            reportReadiness(fixture, stage: "readiness-failed")
            throw error
        }
        reportReadiness(fixture, stage: "readiness-passed")
        fixture.window.performClose(nil)
        try await eventually("Native close did not present an actual attached SwiftUI sheet") {
            fixture.workspace.pendingChange != nil
                && fixture.window.attachedSheet?.isVisible == true
                && fixture.window.attachedSheet?.sheetParent === fixture.window
        }
        fixture.window.capturedSheet = fixture.window.attachedSheet
        XCTAssertFalse(fixture.workspace.isClosed)
    }

    private func hasObserver(_ view: NSView) -> Bool {
        view is NativeProjectWindowLifecycle.ObserverView || view.subviews.contains(where: hasObserver)
    }

    private func reportReadiness(_ fixture: SheetCloseWindow, stage: String) {
        let observerMounted = fixture.window.contentView.map(hasObserver) ?? false
        let proxy = fixture.window.delegate as? NativeWindowCloseProxy
        // Closed labels and booleans only; no titles, IDs, payloads or callbacks
        // inserted into the native safety checks.
        print("SHEET-CLOSE-SETUP stage=\(stage) active=\(NSApp.isActive) key=\(fixture.window.isKeyWindow) visible=\(fixture.window.isVisible) protected=\(fixture.workspace.nativeCloseIsProtected()) nativeBridge=\(proxy != nil) bridgeInstalled=\(proxy?.isInstalled == true) observerMounted=\(observerMounted) regularPolicy=\(NSApp.activationPolicy() == .regular)")
    }

    private func pressSheetButton(_ name: String, in window: NSWindow) async throws {
        var button: AXUIElement?
        try await eventually("Actual sheet button unavailable through own-process AX: \(name)") {
            button = try self.ownSheetButton(name, windowTitle: window.title)
            return button != nil
        }
        let target = try XCTUnwrap(button)
        try configureAXTimeout(target)
        let status = AXUIElementPerformAction(target, kAXPressAction as CFString)
        guard status == .success else { throw SheetCloseFailure.ax(status.rawValue) }
    }

    /// MainActor self-AX follows the existing hosted controls fixture. No trust
    /// prompt, external process, private accessibility method or coordinate tap.
    private func ownSheetButton(_ name: String, windowTitle: String) throws -> AXUIElement? {
        let application = AXUIElementCreateApplication(getpid())
        try configureAXTimeout(application)
        let deadline = ContinuousClock.now + .seconds(1)
        func read(_ element: AXUIElement, _ attribute: String) throws -> CFTypeRef? {
            guard ContinuousClock.now < deadline else { throw SheetCloseFailure.axTraversalLimit }
            try configureAXTimeout(element)
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
            guard status != .apiDisabled, status != .cannotComplete else { throw SheetCloseFailure.ax(status.rawValue) }
            return status == .success ? value : nil
        }
        guard let windows = try read(application, kAXWindowsAttribute) as? [AXUIElement] else {
            throw SheetCloseFailure.missingAXWindows
        }
        var target: AXUIElement?
        for window in windows {
            if try read(window, kAXTitleAttribute) as? String == windowTitle { target = window }
        }
        guard let target else { return nil }
        // Search only this window's native sheet, never a sibling's button.
        let children = try read(target, kAXChildrenAttribute) as? [AXUIElement] ?? []
        let sheets = try children.filter { try read($0, kAXRoleAttribute) as? String == kAXSheetRole }
        var queue: [(AXUIElement, Int)] = sheets.map { ($0, 0) }
        var seen: [AXUIElement] = []
        while !queue.isEmpty {
            guard seen.count < 256 else { throw SheetCloseFailure.axTraversalLimit }
            let (element, depth) = queue.removeFirst()
            if seen.contains(where: { CFEqual($0, element) }) { continue }
            guard depth <= 20 else { throw SheetCloseFailure.axTraversalLimit }
            seen.append(element)
            if try read(element, kAXRoleAttribute) as? String == kAXButtonRole {
                let title = try read(element, kAXTitleAttribute) as? String
                let description = try read(element, kAXDescriptionAttribute) as? String
                if title == name || description == name {
                    guard (try read(element, kAXEnabledAttribute) as? NSNumber)?.boolValue == true else { return nil }
                    return element
                }
            }
            if let children = try read(element, kAXChildrenAttribute) as? [AXUIElement] {
                guard queue.count + seen.count + children.count <= 256 else { throw SheetCloseFailure.axTraversalLimit }
                queue.append(contentsOf: children.map { ($0, depth + 1) })
            }
        }
        return nil
    }

    private func configureAXTimeout(_ element: AXUIElement) throws {
        let status = AXUIElementSetMessagingTimeout(element, 0.25)
        guard status == .success else { throw SheetCloseFailure.axTimeoutConfiguration(status.rawValue) }
    }

    private func eventually(_ message: String, _ predicate: @MainActor () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(try predicate()) {
            guard ContinuousClock.now < deadline else {
                XCTFail(message)
                throw SheetCloseFailure.timedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Runs once, synchronously on the actual native end-sheet notification stack.
/// It never posts a notification or ends a sheet. Removing the observer before
/// intervention also prevents a replacement sheet or cleanup from reentering it.
@MainActor private final class SheetEndIntervention {
    private var token: NSObjectProtocol?
    private(set) var count = 0

    init(window: NSWindow, action: @escaping @MainActor () -> Void) {
        token = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification, object: window, queue: nil
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.stop()
                self.count += 1
                XCTAssertNil(window.attachedSheet, "Intervention requires actual native detachment")
                action()
            }
        }
    }

    func stop() {
        if let token { NotificationCenter.default.removeObserver(token) }
        token = nil
    }
}

@MainActor private final class SheetCloseFixture {
    let storage: WorkspacePresentationMemoryStorage
    let library: NativeChatLibraryService
    let first: SheetCloseWindow
    let second: SheetCloseWindow

    private init(storage: WorkspacePresentationMemoryStorage, library: NativeChatLibraryService,
                 first: SheetCloseWindow, second: SheetCloseWindow) {
        self.storage = storage; self.library = library; self.first = first; self.second = second
    }

    static func make() async throws -> SheetCloseFixture {
        let owner = LocalProfileID(), storage = WorkspacePresentationMemoryStorage()
        let coordinator = WorkspacePresentationCoordinator(ownerID: owner, storage: storage)
        await coordinator.load()
        let library = NativeChatLibraryService(ownerID: owner, profile: SheetCloseProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        let first = try SheetCloseWindow(session: coordinator.claim(sceneID: nil), library: library,
            title: "Sheet close A " + UUID().uuidString, text: "Synthetic A unsent draft e\u{301} 👩‍💻")
        let second = try SheetCloseWindow(session: coordinator.claim(sceneID: nil), library: library,
            title: "Sheet close B " + UUID().uuidString, text: "Synthetic B must remain open")
        second.window.makeKeyAndOrderFront(nil)
        first.window.makeKeyAndOrderFront(nil)
        return SheetCloseFixture(storage: storage, library: library, first: first, second: second)
    }

    func close() async {
        await first.closeFixture()
        await second.closeFixture()
        _ = await library.drainShutdown()
    }
}

/// Diagnostic override of a public method only. It never defers, suppresses or
/// adds a close attempt; every invocation calls AppKit exactly once.
@MainActor private final class SheetCloseProbeWindow: NSWindow {
    private(set) var performCloseCount = 0
    var fixtureCleanup = false
    var capturedSheet: NSWindow?
    private var sheetEndObserver: NSObjectProtocol?

    override func performClose(_ sender: Any?) {
        performCloseCount += 1
        print("SHEET-CLOSE-BOUNDARY stage=perform-close cleanup=\(fixtureCleanup) count=\(performCloseCount) attached=\(attachedSheet != nil)")
        super.performClose(sender)
    }

    func observeSheetEnd() {
        guard sheetEndObserver == nil else { return }
        sheetEndObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndSheetNotification, object: self, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                print("SHEET-CLOSE-BOUNDARY stage=did-end-sheet cleanup=\(self.fixtureCleanup) attached=\(self.attachedSheet != nil) capturedSheet=\(self.capturedSheet != nil) capturedParent=\(self.capturedSheet?.sheetParent != nil) capturedParentMatches=\(self.capturedSheet?.sheetParent === self) performCloseCount=\(self.performCloseCount)")
            }
        }
    }

    func stopObservingSheetEnd() {
        if let sheetEndObserver { NotificationCenter.default.removeObserver(sheetEndObserver) }
        sheetEndObserver = nil
        capturedSheet = nil
    }
}

@MainActor private final class SheetCloseWindow {
    let session: WorkspacePresentationSession
    let workspace: WorkspaceStore
    let window: SheetCloseProbeWindow
    let paneID: UUID
    let text: String
    var closeCount = 0
    var closeObserved: (() -> Void)?
    var latestAttachment: NativeWindowCloseAttachment?
    private var decisionCount = 0
    private var cleaningUp = false
    var closeTask: Task<ProjectProfileDrainOutcome, Never>?

    init(session: WorkspacePresentationSession, library: NativeChatLibraryService, title: String, text: String) throws {
        self.session = session; self.text = text
        workspace = WorkspaceStore(makeChatRuntime: { SheetCloseNoRuntime() }, presentationSession: session)
        workspace.bindChatLibrary(library)
        paneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
        workspace.drafts[paneID] = text
        window = SheetCloseProbeWindow(contentRect: NSRect(x: 80, y: 80, width: 700, height: 500),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.title = title
        window.observeSheetEnd()
        let workspace = workspace
        window.contentView = NSHostingView(rootView: ZStack {
            Text("Synthetic workspace sheet lifecycle fixture")
            WorkspaceLossPresenter(workspace: workspace)
            NativeProjectWindowLifecycle(ownerID: ObjectIdentifier(workspace), onShouldClose: { [weak self] attachment in
                self?.requestClose(attachment) ?? false
            }, onClose: { [weak self] in
                self?.didClose()
            }, onAttach: { [weak self] in
                self?.latestAttachment = $0
                workspace.bindNativeWindowCloseAttachment($0)
            }).frame(width: 0, height: 0)
        })
    }

    func requestClose(_ attachment: NativeWindowCloseAttachment) -> Bool {
        let sheetBefore = window.attachedSheet != nil
        let allowed = workspace.requestNativeWindowClose(retry: attachment.retry, attachment: attachment)
        // Exactly one store decision, with diagnostic reads afterward.
        decisionCount += 1
        reportCloseState(stage: "store-decision", sheetBefore: sheetBefore, allowed: allowed)
        return allowed
    }

    func didClose() {
        closeCount += 1
        closeObserved?()
        closeTask = workspace.finishNativeClose()
        reportCloseState(stage: "native-will-close")
    }

    func mountObserver(in target: NSWindow, ownerID: ObjectIdentifier? = nil) -> NativeProjectWindowLifecycle.ObserverView {
        let observer = NativeProjectWindowLifecycle.ObserverView(
            ownerID: ownerID ?? ObjectIdentifier(workspace),
            onShouldClose: { [weak self] in self?.requestClose($0) ?? false },
            onClose: { [weak self] in self?.didClose() },
            onAttach: { [weak self] attachment in
                guard let self else { return }
                self.latestAttachment = attachment
                self.workspace.bindNativeWindowCloseAttachment(attachment)
            })
        target.contentView?.addSubview(observer)
        return observer
    }

    func reportCloseState(stage: String, sheetBefore: Bool = false, allowed: Bool = false) {
        let proxy = window.delegate as? NativeWindowCloseProxy
        print("SHEET-CLOSE-STATE stage=\(stage) cleanup=\(cleaningUp) sheetBefore=\(sheetBefore) sheetAfter=\(window.attachedSheet != nil) allowed=\(allowed) proxyInstalled=\(proxy?.isInstalled == true) protected=\(workspace.nativeCloseIsProtected()) pending=\(workspace.pendingChange != nil) error=\(workspace.errorMessage != nil) frozen=\(workspace.isInputFrozen) closed=\(workspace.isClosed) visible=\(window.isVisible) closeCount=\(closeCount) decisionCount=\(decisionCount) performCloseCount=\(window.performCloseCount)")
    }

    func closeFixture() async {
        // Cleanup only, after assertions/throw: never used to satisfy close.
        cleaningUp = true
        window.fixtureCleanup = true
        reportCloseState(stage: "fixture-cleanup")
        workspace.cancelPendingChange()
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.orderOut(nil)
        window.close()
        _ = await workspace.finishNativeClose()?.value
        window.contentView = nil
        window.stopObservingSheetEnd()
        session.release()
    }
}

private actor SheetCloseProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

private struct SheetCloseNoRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Sheet fixture must never start provider work")
        return AsyncThrowingStream { $0.finish(throwing: SheetCloseFailure.unexpectedProvider) }
    }
    func cancel(requestID: String) async {}
}

private enum SheetCloseFailure: Error {
    case timedOut, missingAXWindows, axTraversalLimit, unexpectedProvider
    case ax(Int32)
    case axTimeoutConfiguration(Int32)
}

@MainActor private final class SheetEditorSaveChooser: EditedCopyDestinationChoosing {
    weak var window: NSWindow?
    let cancelled: Bool
    private(set) var calls = 0
    private(set) var wasDetached = false
    let root: URL
    init(window: NSWindow, cancelled: Bool) throws {
        self.window = window; self.cancelled = cancelled
        root = URL(fileURLWithPath: "/private/tmp/fusion-sheet-create-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }
    func chooseDestination(suggestedName: String, purpose: EditedCopyPurpose) -> URL? {
        calls += 1
        wasDetached = window != nil && window?.attachedSheet == nil
        XCTAssertTrue(wasDetached, "Save destination selection must begin after AppKit detached the loss sheet")
        return cancelled ? nil : root.appendingPathComponent("synthetic-save.txt")
    }
}

private actor SheetEditorSaveWriter: EditedCopyWriting {
    private(set) var calls: [Data] = []
    func createNewFile(_ bytes: Data, to destination: URL) async -> EditedCopyCreationResult {
        calls.append(bytes)
        return await AtomicEditedCopyWriter().createNewFile(bytes, to: destination)
    }
    func writeNewCopy(_ bytes: Data, to destination: URL) async -> EditedCopyWriteOutcome {
        calls.append(bytes)
        return .exported
    }
}
