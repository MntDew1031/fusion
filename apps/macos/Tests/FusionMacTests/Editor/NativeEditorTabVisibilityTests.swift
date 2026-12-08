import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Hosted production editor chrome with supplied-byte drafts; no app bootstrap,
/// project admission, persistent library, account adapter, or runtime request.
@MainActor
final class NativeEditorTabVisibilityTests: XCTestCase {
    func testContextualCodeCombinesFileTabsWithExplorerToolbar() async throws {
        let workspace = WorkspaceStore(makeChatRuntime: { NoTabRuntime() })
        workspace.projects = NativeProjectServices(profileID: LocalProfileID()).makeWindow()
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let paneID = try XCTUnwrap(workspace.layout.workTabs.first(where: { $0.kind == .code })?.id)
        workspace.createNewFile(paneID: paneID)
        let buffer = try XCTUnwrap(workspace.projects?.editors.pane(paneID: paneID)?.selectedBuffer)
        let host = NSHostingView(rootView: LocalProjectPaneView(workspace: workspace, paneID: paneID)
            .environment(\.workspacePaneRole, .contextual))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        defer { window.contentView = nil; window.close(); _ = workspace.finishNativeClose() }
        for _ in 0..<15 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
        let strips = descendants(host).compactMap { $0 as? NSScrollView }
            .filter { abs($0.contentView.bounds.height - 36) < 1 }
        XCTAssertEqual(strips.count, 1, "Contextual Code has one file-tab row in its toolbar")
        XCTAssertNotNil(descendants(host).first { $0 is NativeEditorTextView })
        XCTAssertFalse(buffer.session.isClosed)
    }

    func testInitiallySelectedLastTabIsRevealedInCompactEditor() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        await fixture.settle()
        try fixture.capture("initial-last")
        let strip = try fixture.tabStrip()
        XCTAssertGreaterThan(try XCTUnwrap(strip.documentView).bounds.width, strip.contentView.bounds.width)
        try fixture.assertLastTabVisible()
    }

    func testSwitchingTabsRevealsSelectionAndPreservesDirtyBufferUndo() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        await fixture.settle()
        let first = try XCTUnwrap(fixture.pane.buffers.first)
        let last = try XCTUnwrap(fixture.pane.buffers.last)
        try last.session.replaceText("Unsaved eighth file\n")
        try fixture.pane.select(first.id)
        await fixture.settle()
        XCTAssertEqual(try fixture.tabStrip().contentView.bounds.minX, 0, accuracy: 1)
        try fixture.capture("switched-first")
        try fixture.pane.select(last.id)
        await fixture.settle()
        try fixture.assertLastTabVisible()
        XCTAssertEqual(last.document.text, "Unsaved eighth file\n")
        XCTAssertTrue(last.session.undo())
        XCTAssertEqual(last.document.text, "File 8\n")
        XCTAssertEqual(first.document.text, "File 1\n")
        try fixture.capture("switched-last")
    }

    func testNewlyInsertedTabIsRevealed() async throws {
        let fixture = try Fixture(count: 7)
        defer { fixture.dispose() }
        try fixture.pane.select(XCTUnwrap(fixture.pane.buffers.first).id)
        await fixture.settle()
        _ = try fixture.pane.insert(EditorDocument(baseline: EditorTextCodec.decode(Data("New file\n".utf8))),
                                    displayName: "InvoiceComponent8.swift")
        await fixture.settle()
        try fixture.assertLastTabVisible()
        try fixture.capture("inserted-last")
    }

    func testResizingKeepsSelectedLastTabVisible() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        fixture.window.setContentSize(NSSize(width: 1200, height: 360))
        await fixture.settle()
        try fixture.assertLastTabVisible()
        try fixture.capture("wide-last")
        fixture.window.setContentSize(NSSize(width: 480, height: 360))
        await fixture.settle()
        try fixture.assertLastTabVisible()
        try fixture.capture("compact-again")
    }

    func testTypingDoesNotOverrideManualTabStripScrolling() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        await fixture.settle()
        let strip = try fixture.tabStrip()
        strip.contentView.scroll(to: .zero)
        strip.reflectScrolledClipView(strip.contentView)
        await fixture.settle()
        let buffer = try XCTUnwrap(fixture.pane.selectedBuffer)
        try buffer.session.replaceText("Unsaved eighth file\n")
        await fixture.settle()
        XCTAssertEqual(strip.contentView.bounds.minX, 0, accuracy: 1)
        XCTAssertTrue(buffer.session.undo())
        XCTAssertEqual(buffer.document.text, "File 8\n")
    }

    @MainActor private final class Fixture {
        let workspace = WorkspaceStore(makeChatRuntime: { NoTabRuntime() })
        let pane = EditorPaneStore(windowID: UUID(), paneID: UUID())
        let window: NSWindow
        let host: NSHostingView<NativeEditorPaneView>

        init(count: Int = 8) throws {
            _ = NSApplication.shared
            for index in 1...count {
                _ = try pane.insert(EditorDocument(baseline: EditorTextCodec.decode(Data("File \(index)\n".utf8))),
                                    displayName: "InvoiceComponent\(index).swift")
            }
            host = NSHostingView(rootView: NativeEditorPaneView(workspace: workspace, pane: pane))
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
        }

        func settle() async {
            for _ in 0..<15 {
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(20))
            }
        }

        func tabStrip() throws -> NSScrollView {
            try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }
                .first { scrollView in
                    let viewport = scrollView.contentView.bounds
                    guard let document = scrollView.documentView else { return false }
                    return abs(viewport.height - 36) < 1 && document.bounds.width > viewport.width
                })
        }

        func assertLastTabVisible(file: StaticString = #filePath, line: UInt = #line) throws {
            let strip = try tabStrip()
            let document = try XCTUnwrap(strip.documentView)
            XCTAssertEqual(strip.contentView.bounds.maxX, document.bounds.maxX, accuracy: 2,
                           "The complete last tab, including its close action, must be visible", file: file, line: line)
        }

        func capture(_ name: String) throws {
            guard let root = ProcessInfo.processInfo.environment["FUSION_EDITOR_TAB_CAPTURES"] else { return }
            guard DisposableTestRoot.isCapturePath(root, prefix: "fusion-editor-tabs-") else {
                return XCTFail("Capture destination must be a disposable editor fixture")
            }
            let directory = URL(fileURLWithPath: root, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let editor = try XCTUnwrap(descendants(host).compactMap { $0 as? NativeEditorTextView }.first)
            XCTAssertEqual(editor.string, pane.selectedBuffer?.document.text)
            XCTAssertGreaterThan(editor.bounds.height, 100)
            for view in [host] + descendants(host) { view.needsDisplay = true }
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("\(name).png"))
        }

        func dispose() {
            window.contentView = nil
            window.close()
            pane.buffers.forEach { $0.session.dispose() }
        }

        private func descendants(_ root: NSView) -> [NSView] {
            root.subviews.flatMap { [$0] + descendants($0) }
        }
    }
}

private actor NoTabRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("Editor fixture must not dispatch a runtime request")
        return AsyncThrowingStream { $0.finish() }
    }
    func cancel(requestID: String) {}
}
