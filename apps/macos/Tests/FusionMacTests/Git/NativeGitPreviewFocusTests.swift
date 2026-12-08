import AppKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeGitPreviewFocusTests: XCTestCase {
    func testNativeTextFocusRoutesCloseActionToItsVisibleCodePane() throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.chatCode)
        let chat = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let code = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
        workspace.recordKeyboardFocus(chat)
        XCTAssertEqual(workspace.layout.focusedPaneID, chat)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NativeGitPreviewTextView(frame: window.contentView!.bounds)
        view.isEditable = false; view.isSelectable = true
        view.didAcquireFocus = { workspace.recordKeyboardFocus(code) }
        window.contentView?.addSubview(view)
        XCTAssertTrue(window.makeFirstResponder(view))
        XCTAssertEqual(workspace.layout.focusedPaneID, code)
        XCTAssertFalse(view.isEditable)
    }

    func testDetachedAndHiddenPreviewCannotReportNativeFocus() {
        let view = NativeGitPreviewTextView(), parent = NSView()
        var callbacks = 0
        view.didAcquireFocus = { callbacks += 1 }
        XCTAssertFalse(view.becomeFirstResponder())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(parent); parent.addSubview(view)
        parent.isHidden = true
        XCTAssertFalse(view.becomeFirstResponder())
        parent.isHidden = false; view.removeFromSuperview()
        XCTAssertFalse(view.becomeFirstResponder())
        XCTAssertEqual(callbacks, 0)
    }

    func testDismantledPreviewClearsItsFocusCallback() {
        let scroll = NSScrollView(), view = NativeGitPreviewTextView()
        view.didAcquireFocus = { XCTFail("Detached host retained focus routing") }
        scroll.documentView = view
        NativeGitPreviewText.dismantleNSView(scroll, coordinator: .init())
        XCTAssertNil(view.didAcquireFocus)
    }
}
