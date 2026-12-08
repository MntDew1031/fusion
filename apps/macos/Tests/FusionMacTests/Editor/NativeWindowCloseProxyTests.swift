import AppKit
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

/// Never-shown test-owned windows only. No production App, alerts, picker,
/// activation, run loop, source paths, or termination messages are used.
@MainActor
final class NativeWindowCloseProxyTests: XCTestCase {
    func testOriginalDelegateVetoIsPreservedBeforeWorkspaceDecision() {
        let window = makeWindow(), original = OriginalWindowDelegate()
        original.allowsClose = false; window.delegate = original
        var decisions = 0
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { _ in decisions += 1; return true }, onClose: {})
        defer { window.close() }
        XCTAssertFalse(proxy.windowShouldClose(window))
        XCTAssertEqual(original.shouldCloseCount, 1); XCTAssertEqual(decisions, 0)
        original.allowsClose = true
        XCTAssertTrue(proxy.windowShouldClose(window))
        XCTAssertEqual(decisions, 1)
    }

    func testWorkspaceGuardObservesStateAfterOriginalDelegateCallback() {
        let window = makeWindow(), original = OriginalWindowDelegate()
        var revision = 1
        original.onShouldClose = { revision += 1 }
        window.delegate = original
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { _ in revision == 1 }, onClose: {})
        defer { window.close() }
        XCTAssertFalse(proxy.windowShouldClose(window))
        XCTAssertEqual(revision, 2)
    }

    func testRetryUsesPerformCloseAndDoesNotBypassEitherDelegate() {
        let window = makeWindow(), original = OriginalWindowDelegate()
        window.delegate = original
        var retry: (@MainActor () -> Void)?, authorized = false, decisions = 0, closes = 0
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { callback in decisions += 1; retry = callback.retry; return authorized },
            onClose: { closes += 1 })
        XCTAssertFalse(proxy.windowShouldClose(window))
        original.allowsClose = false; authorized = true
        retry?()
        XCTAssertEqual(decisions, 1); XCTAssertEqual(closes, 0)
        original.allowsClose = true
        retry?()
        XCTAssertEqual(decisions, 2); XCTAssertEqual(closes, 1)
        XCTAssertEqual(original.shouldCloseCount, 3)
        XCTAssertEqual(original.closeCount, 1)
        retry?()
        XCTAssertEqual(closes, 1)
    }

    func testOptionalDelegateSelectorsAndNotificationsForwardExactlyOnce() throws {
        let window = makeWindow(), original = OriginalWindowDelegate()
        window.delegate = original
        var rootCloses = 0
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { _ in true }, onClose: { rootCloses += 1 })
        XCTAssertTrue(proxy.responds(to: #selector(NSWindowDelegate.windowWillResize(_:to:))))
        XCTAssertTrue(proxy.responds(to: #selector(NSWindowDelegate.windowDidBecomeKey(_:))))
        let delegate = try XCTUnwrap(window.delegate)
        let size = delegate.windowWillResize?(window, to: NSSize(width: 140, height: 250))
        XCTAssertEqual(size, NSSize(width: 141, height: 251))
        delegate.windowDidBecomeKey?(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        XCTAssertEqual(original.keyCount, 1)
        window.close()
        XCTAssertEqual(rootCloses, 1); XCTAssertEqual(original.closeCount, 1)
        XCTAssertTrue(window.delegate === original)
        proxy.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        XCTAssertEqual(rootCloses, 1); XCTAssertEqual(original.closeCount, 1)
    }

    func testDetachedRepresentableCannotRemoveGuardOrOlderHostReclaimCallbacks() {
        let window = makeWindow()
        var first = 0, latest = 0
        let old = NativeProjectWindowLifecycle.ObserverView(ownerID: ObjectIdentifier(self), onShouldClose: { _ in first += 1; return false },
                                                           onClose: {}, onAttach: { _ in })
        window.contentView = old
        let new = NativeProjectWindowLifecycle.ObserverView(ownerID: ObjectIdentifier(self), onShouldClose: { _ in latest += 1; return false },
                                                           onClose: {}, onAttach: { _ in })
        window.contentView = new
        NativeProjectWindowLifecycle.dismantleNSView(old, coordinator: ())
        old.update(ownerID: ObjectIdentifier(self), onShouldClose: { _ in first += 1; return true }, onClose: {}, onAttach: { _ in })
        defer { window.close() }
        XCTAssertFalse(window.delegate?.windowShouldClose?(window) ?? true)
        XCTAssertEqual(first, 0); XCTAssertEqual(latest, 1)
        window.contentView = nil
        NativeProjectWindowLifecycle.dismantleNSView(new, coordinator: ())
        XCTAssertFalse(window.delegate?.windowShouldClose?(window) ?? true)
        XCTAssertEqual(latest, 2)
    }

    func testForeignWindowStaleRetryAndReplacedDelegateFailClosed() {
        let window = makeWindow(), other = makeWindow(), replacement = OriginalWindowDelegate()
        var retry: (@MainActor () -> Void)?, protected: (@MainActor () -> Bool)?, clear: (@MainActor () -> Bool)?
        var decisions = 0
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { callback in decisions += 1; retry = callback.retry; return false }, onClose: {},
            onAttach: { protected = $0.isCurrent; clear = $0.compositionIsClear })
        XCTAssertFalse(proxy.windowShouldClose(other)); XCTAssertEqual(decisions, 0)
        XCTAssertFalse(proxy.windowShouldClose(window)); XCTAssertEqual(decisions, 1)
        XCTAssertTrue(protected?() == true); XCTAssertTrue(clear?() == true)
        window.delegate = replacement
        XCTAssertFalse(protected?() ?? true); XCTAssertFalse(clear?() ?? true)
        retry?()
        XCTAssertEqual(replacement.shouldCloseCount, 0)
        XCTAssertEqual(decisions, 1)
        NativeWindowCloseProxy.install(in: window, order: 2, ownerID: ObjectIdentifier(self), onShouldClose: { _ in true }, onClose: {})
        XCTAssertTrue(window.delegate === replacement, "Never overwrite a delegate changed by another owner")
        // Explicitly dispose the test-owned bridge; no app window was involved.
        proxy.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        XCTAssertTrue(window.delegate === replacement)
        window.close(); other.close()
    }

    func testActualNativeMarkedTextBlocksBeforeDelegateOrWorkspaceCanMoveFocus() {
        let window = makeWindow(), original = OriginalWindowDelegate()
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView = text
        XCTAssertTrue(window.makeFirstResponder(text))
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(text.hasMarkedText())
        window.delegate = original
        var decisions = 0
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { _ in decisions += 1; return true }, onClose: {})
        XCTAssertFalse(proxy.compositionIsClear())
        XCTAssertFalse(proxy.windowShouldClose(window))
        XCTAssertEqual(original.shouldCloseCount, 0); XCTAssertEqual(decisions, 0)
        XCTAssertTrue(text.hasMarkedText())
        text.unmarkText()
        XCTAssertTrue(proxy.compositionIsClear()); XCTAssertTrue(proxy.windowShouldClose(window))
        window.close()
    }

    func testClosedAttachmentGettersAndRetryCannotActOnLaterWindow() {
        let window = makeWindow()
        var protected: (@MainActor () -> Bool)?, clear: (@MainActor () -> Bool)?, retry: (@MainActor () -> Void)?
        var decisions = 0
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { callback in retry = callback.retry; decisions += 1; return false }, onClose: {},
            onAttach: { protected = $0.isCurrent; clear = $0.compositionIsClear })
        XCTAssertFalse(proxy.windowShouldClose(window))
        window.close()
        XCTAssertFalse(protected?() ?? true); XCTAssertFalse(clear?() ?? true)
        retry?()
        XCTAssertEqual(decisions, 1)
    }

    func testOldAttachmentGettersAndRetryCannotActAfterHostReplacement() {
        let window = makeWindow()
        var oldProtected: (@MainActor () -> Bool)?, oldClear: (@MainActor () -> Bool)?
        var retry: (@MainActor () -> Void)?, newProtected: (@MainActor () -> Bool)?
        var latestDecisions = 0
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { retry = $0.retry; return false }, onClose: {},
            onAttach: { oldProtected = $0.isCurrent; oldClear = $0.compositionIsClear })
        XCTAssertFalse(proxy.windowShouldClose(window))
        NativeWindowCloseProxy.install(in: window, order: 2, ownerID: ObjectIdentifier(self),
            onShouldClose: { _ in latestDecisions += 1; return false }, onClose: {},
            onAttach: { newProtected = $0.isCurrent })
        XCTAssertFalse(oldProtected?() ?? true); XCTAssertFalse(oldClear?() ?? true)
        XCTAssertTrue(newProtected?() == true)
        retry?()
        XCTAssertEqual(latestDecisions, 0)
        window.close()
    }

    func testOrdinaryRepresentableUpdateDoesNotRepublishObservableAttachment() {
        let window = makeWindow()
        var publications = 0, latestDecisions = 0
        NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self), onShouldClose: { _ in true }, onClose: {},
            onAttach: { _ in publications += 1 })
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { _ in latestDecisions += 1; return false }, onClose: {},
            onAttach: { _ in publications += 1 })
        XCTAssertEqual(publications, 1)
        XCTAssertFalse(proxy.windowShouldClose(window)); XCTAssertEqual(latestDecisions, 1)
        NativeWindowCloseProxy.install(in: window, order: 2, ownerID: ObjectIdentifier(self), onShouldClose: { _ in false }, onClose: {},
            onAttach: { _ in publications += 1 })
        XCTAssertEqual(publications, 2)
        window.close()
    }

    func testSameOrderOwnerReplacementAndABACannotReviveOldCapabilities() throws {
        let window = makeWindow(), ownerA = NSObject(), ownerB = NSObject()
        defer { window.close() }
        var first: NativeWindowCloseAttachment?, second: NativeWindowCloseAttachment?, returned: NativeWindowCloseAttachment?
        var decisions = 0
        NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(ownerA),
            onShouldClose: { _ in decisions += 1; return false }, onClose: {}, onAttach: { first = $0 })
        let a = try XCTUnwrap(first)
        NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(ownerB),
            onShouldClose: { _ in decisions += 1; return false }, onClose: {}, onAttach: { second = $0 })
        let b = try XCTUnwrap(second)
        XCTAssertNotEqual(a.ownerLeaseID, b.ownerLeaseID)
        XCTAssertFalse(a.isCurrent()); XCTAssertFalse(a.compositionIsClear())
        a.retry(); XCTAssertEqual(decisions, 0)
        NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(ownerA),
            onShouldClose: { _ in decisions += 1; return false }, onClose: {}, onAttach: { returned = $0 })
        let nextA = try XCTUnwrap(returned)
        XCTAssertNotEqual(a.ownerLeaseID, nextA.ownerLeaseID)
        XCTAssertFalse(a.isCurrent()); XCTAssertFalse(b.isCurrent())
        a.retry(); b.retry(); XCTAssertEqual(decisions, 0)
        XCTAssertTrue(nextA.isCurrent())
        nextA.retry(); XCTAssertEqual(decisions, 1)
    }

    func testReentrantWindowAttachmentCannotPublishDisplacedCapability() throws {
        let window = makeWindow(), displaced = NSObject(), current = NSObject()
        defer { window.close() }
        var oldPublications = 0, currentAttachment: NativeWindowCloseAttachment?
        NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(displaced),
            onShouldClose: { _ in XCTFail("Displaced owner received close"); return false }, onClose: {},
            onAttach: { _ in oldPublications += 1 }, onAttachWindow: { window in
                NativeWindowCloseProxy.install(in: window, order: 2, ownerID: ObjectIdentifier(current),
                    onShouldClose: { _ in false }, onClose: {}, onAttach: { currentAttachment = $0 })
            })
        XCTAssertEqual(oldPublications, 0)
        XCTAssertTrue(try XCTUnwrap(currentAttachment).isCurrent())
    }

    func testOwnerLeaseIsDistinctAcrossWindows() throws {
        let firstWindow = makeWindow(), secondWindow = makeWindow()
        defer { firstWindow.close(); secondWindow.close() }
        var first: NativeWindowCloseAttachment?, second: NativeWindowCloseAttachment?
        NativeWindowCloseProxy.install(in: firstWindow, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { _ in false }, onClose: {}, onAttach: { first = $0 })
        NativeWindowCloseProxy.install(in: secondWindow, order: 1, ownerID: ObjectIdentifier(self),
            onShouldClose: { _ in false }, onClose: {}, onAttach: { second = $0 })
        XCTAssertNotEqual(try XCTUnwrap(first).ownerLeaseID, try XCTUnwrap(second).ownerLeaseID)
    }

    func testWorkspaceCannotStartCloseFromAnotherStillInstalledWindow() async throws {
        let firstWindow = makeWindow(), secondWindow = makeWindow(), workspace = WorkspaceStore()
        defer { firstWindow.close(); secondWindow.close() }
        var first: NativeWindowCloseAttachment?
        var firstDecisions = 0, secondDecisions = 0, closes = 0
        NativeWindowCloseProxy.install(in: firstWindow, order: 1, ownerID: ObjectIdentifier(workspace),
            onShouldClose: { attachment in
                firstDecisions += 1
                return workspace.requestNativeWindowClose(retry: attachment.retry, attachment: attachment)
            }, onClose: { closes += 1 }, onAttach: {
                first = $0; workspace.bindNativeWindowCloseAttachment($0)
            })
        NativeWindowCloseProxy.install(in: secondWindow, order: 1, ownerID: ObjectIdentifier(workspace),
            onShouldClose: { attachment in
                secondDecisions += 1
                return workspace.requestNativeWindowClose(retry: attachment.retry, attachment: attachment)
            }, onClose: { closes += 1 }, onAttach: { workspace.bindNativeWindowCloseAttachment($0) })
        let olderWindow = try XCTUnwrap(first)
        XCTAssertTrue(olderWindow.isCurrent(), "The first native proxy is still installed; owner-lease admission must reject it")
        olderWindow.retry()
        XCTAssertEqual(firstDecisions, 1)
        XCTAssertEqual(secondDecisions, 0)
        XCTAssertEqual(closes, 0)
        XCTAssertNil(workspace.pendingChange)
        XCTAssertFalse(workspace.isInputFrozen)
        let closing = try XCTUnwrap(workspace.finishNativeClose())
        _ = await closing.value
    }

    func testWorkspaceRejectsStaleForeignAndRetiredAttachmentPublication() async throws {
        let window = makeWindow(), otherWindow = makeWindow(), workspace = WorkspaceStore(), otherOwner = NSObject()
        defer { window.close(); otherWindow.close() }
        var first: NativeWindowCloseAttachment?, current: NativeWindowCloseAttachment?, foreign: NativeWindowCloseAttachment?
        var decisions = 0
        NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(workspace),
            onShouldClose: { _ in decisions += 1; return false }, onClose: { _ = workspace.finishNativeClose() },
            onAttach: { first = $0; workspace.bindNativeWindowCloseAttachment($0) })
        NativeWindowCloseProxy.install(in: window, order: 2, ownerID: ObjectIdentifier(workspace),
            onShouldClose: { _ in decisions += 1; return false }, onClose: { _ = workspace.finishNativeClose() },
            onAttach: { current = $0; workspace.bindNativeWindowCloseAttachment($0) })
        let stale = try XCTUnwrap(first), live = try XCTUnwrap(current)
        XCTAssertEqual(stale.ownerLeaseID, live.ownerLeaseID)
        workspace.bindNativeWindowCloseAttachment(stale)
        XCTAssertTrue(workspace.nativeCloseIsProtected())
        NativeWindowCloseProxy.install(in: otherWindow, order: 1, ownerID: ObjectIdentifier(otherOwner),
            onShouldClose: { _ in XCTFail("Foreign window received retry"); return false }, onClose: {}, onAttach: { foreign = $0 })
        workspace.bindNativeWindowCloseAttachment(try XCTUnwrap(foreign))
        XCTAssertTrue(workspace.nativeCloseIsProtected())
        window.close()
        XCTAssertTrue(workspace.isClosed)
        XCTAssertFalse(workspace.nativeCloseIsProtected())
        XCTAssertFalse(workspace.nativeCompositionIsClear())
        workspace.bindNativeWindowCloseAttachment(live)
        stale.retry(); live.retry()
        XCTAssertEqual(decisions, 0)
        XCTAssertFalse(workspace.nativeCloseIsProtected())
        let closing = try XCTUnwrap(workspace.finishNativeClose())
        let outcome = await closing.value
        XCTAssertFalse(outcome.cleanupWarning)
    }

    func testWorkspaceCloseFreezeRejectsReentrantTransferToAnotherWindow() async throws {
        try await reentrantCloseFreeze(.anotherWindow)
    }

    func testWorkspaceCloseFreezeRejectsReentrantOwnerABA() async throws {
        try await reentrantCloseFreeze(.ownerABA)
    }

    func testWorkspaceCloseFreezeAllowsSameOwnerObserverReconstruction() async throws {
        try await reentrantCloseFreeze(.sameOwnerReconstruction)
    }

    private enum CloseFreezeAttachmentChange {
        case anotherWindow, ownerABA, sameOwnerReconstruction
    }

    private func reentrantCloseFreeze(_ change: CloseFreezeAttachmentChange) async throws {
        let window = makeWindow(), otherWindow = makeWindow()
        let workspace = WorkspaceStore(), interveningOwner = NSObject()
        defer { window.close(); otherWindow.close() }
        var original: NativeWindowCloseAttachment?, current: NativeWindowCloseAttachment?
        var decisions = 0, changes = 0, closes = 0
        let shouldClose: @MainActor (NativeWindowCloseAttachment) -> Bool = { attachment in
            decisions += 1
            return workspace.requestNativeWindowClose(retry: attachment.retry, attachment: attachment)
        }
        let bind: @MainActor (NativeWindowCloseAttachment) -> Void = {
            current = $0; workspace.bindNativeWindowCloseAttachment($0)
        }
        let proxy = NativeWindowCloseProxy.install(in: window, order: 1, ownerID: ObjectIdentifier(workspace),
            onShouldClose: shouldClose, onClose: { closes += 1 }, onAttach: {
                original = $0; bind($0)
            })
        let origin = try XCTUnwrap(original)
        let layoutBefore = workspace.layout
        XCTAssertTrue(origin.isCurrent())
        XCTAssertFalse(workspace.isInputFrozen)
        XCTAssertNil(workspace.pendingChange)
        XCTAssertNil(workspace.errorMessage)

        // Observation fires synchronously inside the real close freeze. No
        // snapshot, editor contents or composition state changes in this race.
        withObservationTracking { _ = workspace.isInputFrozen } onChange: {
            MainActor.assumeIsolated {
                changes += 1
                switch change {
                case .anotherWindow:
                    NativeWindowCloseProxy.install(in: otherWindow, order: 1, ownerID: ObjectIdentifier(workspace),
                        onShouldClose: shouldClose, onClose: { closes += 1 }, onAttach: bind)
                case .ownerABA:
                    NativeWindowCloseProxy.install(in: window, order: 2, ownerID: ObjectIdentifier(interveningOwner),
                        onShouldClose: { _ in XCTFail("Intervening owner received close"); return false }, onClose: {})
                    NativeWindowCloseProxy.install(in: window, order: 3, ownerID: ObjectIdentifier(workspace),
                        onShouldClose: shouldClose, onClose: { closes += 1 }, onAttach: bind)
                case .sameOwnerReconstruction:
                    NativeWindowCloseProxy.install(in: window, order: 2, ownerID: ObjectIdentifier(workspace),
                        onShouldClose: shouldClose, onClose: { closes += 1 }, onAttach: bind)
                }
            }
        }

        // Exercise the exact native delegate admission, without actually
        // disposing a workspace if an invalid approval escapes on the RED run.
        let approved = proxy.windowShouldClose(window)
        let latest = try XCTUnwrap(current)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(decisions, 1)
        XCTAssertEqual(closes, 0)
        XCTAssertEqual(workspace.layout, layoutBefore)
        XCTAssertFalse(workspace.isClosed)
        XCTAssertNil(workspace.pendingChange)
        XCTAssertTrue(latest.isCurrent())
        XCTAssertTrue(workspace.nativeCloseIsProtected())
        if change == .sameOwnerReconstruction {
            XCTAssertEqual(origin.ownerLeaseID, latest.ownerLeaseID)
            XCTAssertFalse(origin.isCurrent(), "The old order remains invalid despite the stable owner lease")
            XCTAssertTrue(approved)
            XCTAssertTrue(workspace.isInputFrozen)
            XCTAssertNil(workspace.errorMessage)
        } else {
            XCTAssertNotEqual(origin.ownerLeaseID, latest.ownerLeaseID)
            XCTAssertFalse(approved, "A close approval must not escape after its originating owner lease changes")
            XCTAssertFalse(workspace.isInputFrozen, "Refused admission must release its input freeze")
            XCTAssertNotNil(workspace.errorMessage, "Refused admission must explain why this workspace remains open")
        }
        let closing = try XCTUnwrap(workspace.finishNativeClose())
        let outcome = await closing.value
        XCTAssertFalse(outcome.cleanupWarning)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }
}

@MainActor
private final class OriginalWindowDelegate: NSObject, NSWindowDelegate {
    var allowsClose = true
    var shouldCloseCount = 0, closeCount = 0, keyCount = 0
    var onShouldClose: (() -> Void)?
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        shouldCloseCount += 1; onShouldClose?(); return allowsClose
    }
    func windowWillClose(_ notification: Notification) { closeCount += 1 }
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        NSSize(width: frameSize.width + 1, height: frameSize.height + 1)
    }
    func windowDidBecomeKey(_ notification: Notification) { keyCount += 1 }
}
