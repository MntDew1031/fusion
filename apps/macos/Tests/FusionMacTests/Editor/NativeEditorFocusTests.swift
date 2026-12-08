import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorFocusTests: XCTestCase {
    func testNativePreviewFocusAfterAnotherPaneRoutesCommandsToPreviewOwner() throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.allThree)
        let code = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
        let chat = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let session = try makeSession()
        let host = NativeEditorMountView()
        host.bind(session, onFocus: { workspace.recordKeyboardFocus(code) })
        let window = mountInHiddenWindow([host])
        defer {
            host.unbind()
            window.contentView = nil
            window.close()
            session.dispose()
        }
        let text = try nativeText(in: host)
        workspace.focus(chat)
        let focusRequest = workspace.keyboardFocusRequest
        XCTAssertTrue(window.makeFirstResponder(text))
        XCTAssertEqual(workspace.layout.focusedPaneID, code)
        XCTAssertEqual(workspace.keyboardFocusRequest, focusRequest, "Native focus must not create another focus request")
        workspace.requestClose(workspace.layout.focusedPaneID)
        XCTAssertFalse(workspace.layout.panes.contains { $0.id == code })
        XCTAssertTrue(workspace.layout.panes.contains { $0.id == chat })
    }

    func testCapturedOldFocusCallbacksCannotFireAfterTransferUnmountOrDispose() throws {
        let session = try makeSession()
        let first = NativeEditorMountView(), second = NativeEditorMountView()
        let window = mountInHiddenWindow([first, second])
        defer {
            first.unbind(); second.unbind()
            window.contentView = nil
            window.close()
            session.dispose()
        }
        var firstCount = 0, secondCount = 0
        first.bind(session, onFocus: { firstCount += 1 })
        let text = try nativeText(in: first)
        let oldCallback = try XCTUnwrap(text.didAcquireFocus)
        second.bind(session, onFocus: { secondCount += 1 })
        first.unbind()
        oldCallback()
        XCTAssertEqual(firstCount, 0)
        XCTAssertEqual(secondCount, 0)
        XCTAssertTrue(window.makeFirstResponder(text))
        XCTAssertEqual(secondCount, 1)
        let currentCallback = try XCTUnwrap(text.didAcquireFocus)
        second.unbind()
        currentCallback()
        XCTAssertEqual(secondCount, 1)
        session.dispose()
        currentCallback(); oldCallback()
        XCTAssertEqual(firstCount, 0)
        XCTAssertEqual(secondCount, 1)
    }

    private func makeSession() throws -> NativeEditorSession {
        NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data("preview".utf8))),
                            mode: .readOnlySnapshot)
    }
    private func nativeText(in host: NativeEditorMountView) throws -> NativeEditorTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NativeEditorTextView)
    }
    private func mountInHiddenWindow(_ hosts: [NativeEditorMountView]) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: window.contentLayoutRect)
        window.contentView = content
        for host in hosts {
            host.frame = content.bounds
            content.addSubview(host)
        }
        return window
    }
}
