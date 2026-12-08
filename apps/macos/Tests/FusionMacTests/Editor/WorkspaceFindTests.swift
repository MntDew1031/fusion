import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceFindTests: XCTestCase {
    func testActualFindDoneRestoresEditorInSwiftUIComposerHierarchy() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        let pane = try XCTUnwrap(f.workspace.projects?.editors.pane(paneID: f.firstPaneID))
        let hosting = NSHostingView(rootView: FindFocusHierarchy(workspace: f.workspace, pane: pane, chatPaneID: f.chatPaneID))
        f.window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        for _ in 0..<20 { await Task.yield() }
        let composer = try XCTUnwrap(descendants(hosting).compactMap { $0 as? NSTextView }.first { $0.string == "Composer focus fixture" })
        XCTAssertTrue(f.window.makeFirstResponder(composer))
        f.workspace.recordKeyboardFocus(f.chatPaneID)
        XCTAssertTrue(f.first.session.showFind())
        let bar = try XCTUnwrap(f.firstScroll.findBarView)
        let done = try XCTUnwrap(descendants(bar).compactMap { $0 as? NSButton }.first { $0.title == "Done" })
        done.performClick(nil)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(f.firstScroll.isFindBarVisible)
        XCTAssertTrue(f.window.firstResponder === f.firstScroll.documentView)
        XCTAssertEqual(f.workspace.layout.focusedPaneID, f.firstPaneID)
    }

    func testQueuedFindRestorationCannotFocusDetachedAttachmentAndHideRestoresItsOwnEditor() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        XCTAssertTrue(f.first.session.showFind())
        f.hideFind(f.firstScroll)
        f.firstHost.unbind()
        f.workspace.selectWorkTab(id: f.secondPaneID)
        let other = try XCTUnwrap(f.secondScroll.documentView as? NSTextView)
        XCTAssertTrue(f.window.makeFirstResponder(other))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(f.window.firstResponder === other)

        XCTAssertTrue(f.second.session.showFind())
        let outside = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        try XCTUnwrap(f.window.contentView).addSubview(outside)
        XCTAssertTrue(f.window.makeFirstResponder(outside))
        f.hideFind(f.secondScroll)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(f.window.firstResponder === other)
        XCTAssertEqual(f.workspace.layout.focusedPaneID, f.secondPaneID)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    func testFindTargetsOnlyFocusedCodePaneAndMountedDocument() throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.workspace.recordKeyboardFocus(f.chatPaneID)
        XCTAssertFalse(f.workspace.canFindFocusedDocument)
        XCTAssertFalse(f.workspace.findFocusedDocument())
        f.workspace.recordKeyboardFocus(f.firstPaneID)
        XCTAssertTrue(f.workspace.canFindFocusedDocument)
        XCTAssertTrue(f.workspace.findFocusedDocument())
        XCTAssertTrue(f.firstScroll.isFindBarVisible)
        XCTAssertFalse(f.secondScroll.isFindBarVisible)
        f.hideFind(f.firstScroll)
        f.workspace.recordKeyboardFocus(f.secondPaneID)
        XCTAssertEqual(f.workspace.layout.focusedPaneID, f.firstPaneID)
        f.workspace.selectWorkTab(id: f.secondPaneID)
        f.workspace.recordKeyboardFocus(f.secondPaneID)
        XCTAssertTrue(f.workspace.findFocusedDocument())
        XCTAssertFalse(f.firstScroll.isFindBarVisible)
        XCTAssertTrue(f.secondScroll.isFindBarVisible)
        f.secondHost.unbind()
        XCTAssertFalse(f.workspace.canFindFocusedDocument)
        XCTAssertFalse(f.workspace.findFocusedDocument())
    }

    func testToolbarFindEstablishesEditorOriginAndKeepsSelectionAndUndo() throws {
        let f = try Fixture()
        defer { f.dispose() }
        try f.first.session.replaceText("find this text")
        let text = try XCTUnwrap(f.firstScroll.documentView as? NSTextView)
        text.setSelectedRange(NSRange(location: 5, length: 4))
        let other = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        try XCTUnwrap(f.window.contentView).addSubview(other)
        XCTAssertTrue(f.window.makeFirstResponder(other))
        f.workspace.recordKeyboardFocus(f.chatPaneID)
        XCTAssertTrue(f.first.session.showFind())
        XCTAssertEqual(f.workspace.layout.focusedPaneID, f.firstPaneID)
        XCTAssertTrue(f.firstScroll.isFindBarVisible)
        f.hideFind(f.firstScroll)
        XCTAssertEqual(f.workspace.layout.focusedPaneID, f.firstPaneID)
        XCTAssertEqual(text.selectedRange(), NSRange(location: 5, length: 4))
        XCTAssertTrue(f.first.session.undo())
        XCTAssertEqual(f.first.document.text, "before")
    }

    func testFindRefusesPendingLossReviewAndNeverUsesAnotherWindow() throws {
        let f = try Fixture()
        let other = try Fixture()
        defer { f.dispose(); other.dispose() }
        f.workspace.recordKeyboardFocus(f.firstPaneID)
        other.workspace.selectWorkTab(id: other.secondPaneID)
        other.workspace.recordKeyboardFocus(other.secondPaneID)
        XCTAssertTrue(f.workspace.findFocusedDocument())
        XCTAssertFalse(other.firstScroll.isFindBarVisible)
        XCTAssertFalse(other.secondScroll.isFindBarVisible)
        f.hideFind(f.firstScroll)
        try f.first.session.replaceText("unsaved")
        f.workspace.requestClose(f.firstPaneID)
        XCTAssertTrue(f.workspace.hasPendingConfirmation)
        XCTAssertFalse(f.workspace.canFindFocusedDocument)
        XCTAssertFalse(f.workspace.findFocusedDocument())
        XCTAssertFalse(f.firstScroll.isFindBarVisible)
    }

    @MainActor private final class Fixture {
        let workspace = WorkspaceStore()
        let window: NSWindow
        let chatPaneID: UUID
        let firstPaneID: UUID
        let secondPaneID: UUID
        let first: EditorBufferStore
        let second: EditorBufferStore
        let firstHost = NativeEditorMountView(frame: NSRect(x: 0, y: 0, width: 350, height: 300))
        let secondHost = NativeEditorMountView(frame: NSRect(x: 350, y: 0, width: 350, height: 300))
        let firstScroll: NSScrollView
        let secondScroll: NSScrollView

        init() throws {
            workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
            workspace.nativeCloseIsProtected = { true }
            workspace.requestPreset(.chatCode)
            chatPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .chat })?.id)
            firstPaneID = try XCTUnwrap(workspace.layout.panes.first(where: { $0.kind == .code })?.id)
            workspace.add(.code)
            secondPaneID = workspace.layout.focusedPaneID
            workspace.selectWorkTab(id: firstPaneID)
            let document = EditorDocument(baseline: try EditorTextCodec.decode(Data("before".utf8)))
            first = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document, displayName: "one.txt", paneID: firstPaneID)
            second = try XCTUnwrap(workspace.projects).editors.insertCopy(document: document, displayName: "two.txt", paneID: secondPaneID)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let content = try XCTUnwrap(window.contentView)
            content.addSubview(firstHost); content.addSubview(secondHost)
            let workspace = workspace, firstID = firstPaneID, secondID = secondPaneID
            firstHost.bind(first.session, onFocus: { workspace.recordKeyboardFocus(firstID) })
            secondHost.bind(second.session, onFocus: { workspace.recordKeyboardFocus(secondID) })
            firstScroll = try XCTUnwrap(firstHost.subviews.first as? NSScrollView)
            secondScroll = try XCTUnwrap(secondHost.subviews.first as? NSScrollView)
        }

        func hideFind(_ scroll: NSScrollView) {
            let item = NSMenuItem(title: "Done", action: nil, keyEquivalent: "")
            item.tag = NSTextFinder.Action.hideFindInterface.rawValue
            (scroll.documentView as? NSTextView)?.performTextFinderAction(item)
        }

        func dispose() {
            hideFind(firstScroll); hideFind(secondScroll)
            firstHost.unbind(); secondHost.unbind()
            first.session.dispose(); second.session.dispose()
            window.orderOut(nil)
        }
    }
}

private struct FindFocusHierarchy: View {
    let workspace: WorkspaceStore
    let pane: EditorPaneStore
    let chatPaneID: UUID
    @FocusState private var composerFocused: Bool

    var body: some View {
        HStack {
            TextEditor(text: .constant("Composer focus fixture"))
                .focused($composerFocused)
                .onChange(of: composerFocused) { _, focused in
                    if focused { workspace.recordKeyboardFocus(chatPaneID) }
                }
            NativeEditorPaneView(workspace: workspace, pane: pane)
        }
        .frame(width: 700, height: 300)
    }
}
