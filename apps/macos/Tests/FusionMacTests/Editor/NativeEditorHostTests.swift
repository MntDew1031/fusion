import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorHostTests: XCTestCase {
    func testRoleAppearanceChangeKeepsTextUndoAndRejectsRetiredHost() throws {
        let session = try makeSession("base")
        defer { session.dispose() }
        let old = NativeEditorMountView(), current = NativeEditorMountView()
        old.bind(session)
        current.bind(session)
        let native = try text(in: current)
        try session.replaceText("unsaved")
        try session.select(range: NSRange(location: 1, length: 3))
        let revision = session.document.revision
        session.updateBackground(NSColor(Spectrum.contextPanel), attachmentID: current.attachmentID)
        XCTAssertEqual(native.backgroundColor, NSColor(Spectrum.contextPanel))
        session.updateBackground(NSColor(Spectrum.canvas), attachmentID: old.attachmentID)
        XCTAssertEqual(native.backgroundColor, NSColor(Spectrum.contextPanel))
        session.updateBackground(NSColor(Spectrum.canvas), attachmentID: current.attachmentID)
        XCTAssertEqual(native.backgroundColor, NSColor(Spectrum.canvas))
        XCTAssertEqual(session.document.revision, revision)
        XCTAssertEqual(session.selectedRange, NSRange(location: 1, length: 3))
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "base")
    }

    func testHostRecreationRetainsNativeIdentitySelectionAndUndoHistory() throws {
        let session = try makeSession("base")
        defer { session.dispose() }
        let first = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        first.bind(session)
        let native = try text(in: first)
        try session.replaceText("changed")
        try session.select(range: NSRange(location: 2, length: 3))
        first.unbind()
        let second = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        second.bind(session)
        XCTAssertTrue(try text(in: second) === native)
        XCTAssertEqual(session.selectedRange, NSRange(location: 2, length: 3))
        XCTAssertEqual(session.document.text, "changed")
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "base")
    }

    func testReplacementMountBeforeOldDismantleCannotBeRemovedByStaleToken() throws {
        let session = try makeSession("base")
        defer { session.dispose() }
        let first = NativeEditorMountView(), second = NativeEditorMountView()
        first.bind(session)
        let native = try text(in: first)
        second.bind(session)
        // Even an update from the outgoing host cannot reclaim the surface.
        first.bind(session)
        first.unbind()
        XCTAssertTrue(first.subviews.isEmpty)
        XCTAssertTrue(try text(in: second) === native)
        XCTAssertFalse(session.focus(attachmentID: first.attachmentID, requestID: UUID()))
        session.unmount(attachmentID: first.attachmentID)
        XCTAssertTrue(try text(in: second) === native)
    }

    func testRepeatedHostUpdatesDoNotResetTextHistoryOrSelection() throws {
        let session = try makeSession("base")
        defer { session.dispose() }
        let host = NativeEditorMountView()
        host.bind(session)
        try session.replaceText("changed")
        try session.select(range: NSRange(location: 1, length: 2))
        let revision = session.document.revision
        for _ in 0..<10 { host.bind(session); host.layout() }
        XCTAssertEqual(session.document.revision, revision)
        XCTAssertEqual(session.selectedRange, NSRange(location: 1, length: 2))
        XCTAssertTrue(session.undo())
        XCTAssertEqual(session.document.text, "base")
    }

    func testStaleUnbindRebindAndSessionSwitchCannotReclaimNewerHost() throws {
        let session = try makeSession("base"), other = try makeSession("other")
        defer { session.dispose(); other.dispose() }
        let old = NativeEditorMountView(), current = NativeEditorMountView()
        old.bind(session)
        let native = try text(in: old)
        current.bind(session)
        old.unbind()
        old.bind(session)
        XCTAssertTrue(old.subviews.isEmpty)
        XCTAssertTrue(try text(in: current) === native)
        old.bind(other)
        old.bind(session)
        XCTAssertTrue(old.subviews.isEmpty)
        XCTAssertTrue(try text(in: current) === native)
        session.mount(in: old, attachmentID: old.attachmentID)
        XCTAssertTrue(try text(in: current) === native)
    }

    func testSwitchingSessionDetachesOldSurfaceAndKeepsEachHistoryIndependent() throws {
        let first = try makeSession("first"), second = try makeSession("second")
        defer { first.dispose(); second.dispose() }
        let host = NativeEditorMountView()
        host.bind(first)
        let firstNative = try text(in: host)
        try first.replaceText("changed")
        host.bind(second)
        XCTAssertFalse(try text(in: host) === firstNative)
        XCTAssertEqual(try text(in: host).string, "second")
        XCTAssertFalse(second.undo())
        host.bind(first)
        XCTAssertTrue(try text(in: host) === firstNative)
        XCTAssertTrue(first.undo())
        XCTAssertEqual(first.document.text, "first")
    }

    func testPlainTextConfigurationHasNoAutomaticTransformationsAndUsesNativeFind() throws {
        let session = try makeSession("base")
        defer { session.dispose() }
        let host = NativeEditorMountView()
        host.bind(session)
        let text = try text(in: host)
        XCTAssertFalse(text.isRichText)
        XCTAssertFalse(text.importsGraphics)
        XCTAssertFalse(text.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(text.isAutomaticDashSubstitutionEnabled)
        XCTAssertFalse(text.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(text.isAutomaticSpellingCorrectionEnabled)
        XCTAssertFalse(text.isAutomaticLinkDetectionEnabled)
        XCTAssertFalse(text.isAutomaticDataDetectionEnabled)
        XCTAssertFalse(text.isAutomaticTextCompletionEnabled)
        XCTAssertFalse(text.smartInsertDeleteEnabled)
        if #available(macOS 15.0, *) { XCTAssertEqual(text.writingToolsBehavior, .none) }
        XCTAssertTrue(text.usesFindBar)
        XCTAssertTrue(text.isIncrementalSearchingEnabled)
        XCTAssertNotNil(text.font)
        XCTAssertEqual(text.accessibilityLabel(), "Text editor")
        // No global application/window fallback and no UI launched by this test.
        XCTAssertFalse(session.showFind())
        XCTAssertFalse(session.focus(attachmentID: host.attachmentID, requestID: UUID()))
    }

    func testClosedSessionCannotMountAgain() throws {
        let session = try makeSession("base")
        session.dispose()
        let host = NativeEditorMountView()
        host.bind(session)
        XCTAssertTrue(host.subviews.isEmpty)
    }

    private func makeSession(_ text: String) throws -> NativeEditorSession {
        NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(text.utf8))))
    }

    private func text(in host: NativeEditorMountView) throws -> NSTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NSTextView)
    }
}
