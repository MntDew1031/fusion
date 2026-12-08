import AppKit
import FusionCore
import SwiftTerm
import XCTest
@testable import FusionMac

@MainActor
final class NativeTerminalSearchFocusTests: XCTestCase {
    private enum Failure: Error { case missingHelper, timeout }
    private let replacement = NSRange(location: NSNotFound, length: 0)

    func testSearchFieldFocusUpdatesWorkspaceAfterAnotherPaneWithoutNewFocusRequest() async throws {
        try await fixture { binding, window, container in
            let workspace = WorkspaceStore()
            workspace.add(.terminal)
            let terminal = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .terminal }).id
            let other = try XCTUnwrap(workspace.layout.panes.first { $0.kind != .terminal }).id
            let mount = self.mount(in: container)
            XCTAssertTrue(mount.bind(binding, visible: true, admitsInput: { true },
                                     onFocus: { workspace.recordKeyboardFocus(terminal) }))
            XCTAssertTrue(binding.showFind())
            let field = try XCTUnwrap(self.search(in: binding.hostView))
            let otherView = NSTextView(frame: NSRect(x: 0, y: 0, width: 50, height: 30))
            container.addSubview(otherView)
            XCTAssertTrue(window.makeFirstResponder(otherView))
            workspace.recordKeyboardFocus(other)
            window.update()
            XCTAssertEqual(workspace.layout.focusedPaneID, other)
            let requestBefore = workspace.keyboardFocusRequest
            XCTAssertTrue(window.makeFirstResponder(field))
            XCTAssertTrue(field.currentEditor() === window.firstResponder)
            window.update()
            XCTAssertEqual(workspace.layout.focusedPaneID, terminal)
            XCTAssertEqual(workspace.keyboardFocusRequest, requestBefore, "Reporting child focus must not steal it back into the terminal body")
            XCTAssertTrue(field.currentEditor() === window.firstResponder)
        }
    }

    func testSharedFieldEditorDoesNotAttributeAnUnrelatedFieldToTerminal() async throws {
        try await fixture { binding, window, container in
            let mount = self.mount(in: container)
            var reports = 0
            XCTAssertTrue(mount.bind(binding, visible: true, admitsInput: { true }, onFocus: { reports += 1 }))
            XCTAssertTrue(binding.showFind())
            let field = try XCTUnwrap(self.search(in: binding.hostView))
            window.update()
            XCTAssertEqual(reports, 1)
            let unrelated = NSSearchField(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
            container.addSubview(unrelated)
            XCTAssertTrue(window.makeFirstResponder(unrelated))
            XCTAssertTrue(unrelated.currentEditor() === window.firstResponder)
            window.update()
            XCTAssertEqual(reports, 1)
            XCTAssertTrue(mount.bind(binding, visible: false, admitsInput: { true }, onFocus: { reports += 1 }))
            XCTAssertTrue(unrelated.currentEditor() === window.firstResponder, "Hide must not resign another control's shared field editor")
            XCTAssertTrue(mount.bind(binding, visible: true, admitsInput: { true }, onFocus: { reports += 1 }))
            XCTAssertTrue(window.makeFirstResponder(field)); window.update()
            XCTAssertEqual(reports, 2)
            window.update(); XCTAssertEqual(reports, 2, "Window updates alone are not new user focus")
        }
    }

    func testHideResignsOwnedFieldEditorAndMarkedTextRefusesHideTransferAndUnmount() async throws {
        try await fixture { binding, window, container in
            let old = self.mount(in: container)
            XCTAssertTrue(old.bind(binding, visible: true, admitsInput: { true }))
            XCTAssertTrue(binding.showFind())
            let field = try XCTUnwrap(self.search(in: binding.hostView))
            XCTAssertTrue(window.makeFirstResponder(field)); window.update()
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: self.replacement)
            XCTAssertTrue(editor.hasMarkedText())
            XCTAssertFalse(old.bind(binding, visible: false, admitsInput: { true }))
            let newer = self.mount(in: container)
            XCTAssertFalse(newer.bind(binding, visible: true, admitsInput: { true }))
            old.unbind()
            XCTAssertTrue(binding.ownsHost(attachmentID: old.attachmentID))
            XCTAssertTrue(binding.hostView.superview === old)
            XCTAssertTrue(window.firstResponder === editor)
            editor.unmarkText()
            XCTAssertTrue(old.bind(binding, visible: false, admitsInput: { true }))
            XCTAssertFalse(window.firstResponder === editor, "Hide must release this control's editor even if AppKit hosts it outside the renderer subtree")
            XCTAssertTrue(newer.bind(binding, visible: true, admitsInput: { true }))
            XCTAssertTrue(binding.hostView.superview === newer)
        }
    }

    func testHiddenStaleAndAdmissionRevokedHostsCannotReportChildFocus() async throws {
        try await fixture { binding, window, container in
            let old = self.mount(in: container), newer = self.mount(in: container)
            var oldReports = 0, newReports = 0, admitted = true
            XCTAssertTrue(old.bind(binding, visible: true, admitsInput: { true }, onFocus: { oldReports += 1 }))
            XCTAssertTrue(binding.showFind())
            let field = try XCTUnwrap(self.search(in: binding.hostView))
            window.update(); XCTAssertEqual(oldReports, 1)
            XCTAssertTrue(newer.bind(binding, visible: true, admitsInput: { admitted }, onFocus: { newReports += 1 }))
            old.unbind()
            let other = NSTextView(frame: NSRect(x: 0, y: 0, width: 20, height: 20)); container.addSubview(other)
            XCTAssertTrue(window.makeFirstResponder(other)); window.update()
            admitted = false
            XCTAssertTrue(window.makeFirstResponder(field)); window.update()
            XCTAssertEqual(newReports, 0); XCTAssertEqual(oldReports, 1)
            XCTAssertTrue(window.makeFirstResponder(other)); window.update()
            admitted = true; newer.isHidden = true
            XCTAssertTrue(window.makeFirstResponder(field)); window.update()
            XCTAssertEqual(newReports, 0)
            XCTAssertTrue(window.makeFirstResponder(other)); window.update()
            newer.isHidden = false
            XCTAssertTrue(window.makeFirstResponder(field)); window.update()
            XCTAssertEqual(newReports, 1); XCTAssertEqual(oldReports, 1)
        }
    }

    private func mount(in container: NSView) -> NativeTerminalMountView {
        let mount = NativeTerminalMountView(frame: container.bounds)
        container.addSubview(mount)
        return mount
    }
    private func search(in view: NSView) -> NSSearchField? {
        if let field = view as? NSSearchField { return field }
        for child in view.subviews { if let field = search(in: child) { return field } }
        return nil
    }
    private func until(_ predicate: () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while !(await predicate()) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
    private func fixture(_ body: (NativeTerminalRendererBinding, NSWindow, NSView) async throws -> Void) async throws {
        _ = NSApplication.shared
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/FusionTerminalBootstrap")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.missingHelper }
        let root = URL(fileURLWithPath: "/private/tmp/FusionTerminalSearch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let session = try await NativeTerminalSession.launch(helper: helper, directory: root, identity: .init())
        let binding = NativeTerminalRendererBinding(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500)); window.contentView = container
        do {
            try await until { binding.state == .running }
            try await body(binding, window, container)
        } catch {
            if let input = window.firstResponder as? NSTextView { input.unmarkText() }
            (binding.hostView as! TerminalView).unmarkText()
            try? await session.stop(identity: session.identity)
            try? await until { await session.snapshot().state == .exited }
            _ = await binding.disposeIfExited(); window.close()
            throw error
        }
        if let input = window.firstResponder as? NSTextView { input.unmarkText() }
        try await session.stop(identity: session.identity)
        try await until { await session.snapshot().state == .exited }
        let disposed = await binding.disposeIfExited()
        XCTAssertTrue(disposed)
        window.close()
    }
}
