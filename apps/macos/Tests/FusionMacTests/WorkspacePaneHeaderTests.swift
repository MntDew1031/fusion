import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class WorkspacePaneHeaderTests: XCTestCase {
    func testHeaderKeepsContentBelowReservedSeparatorAtCompactAndWideWidths() async throws {
        let workspace = WorkspaceStore()
        workspace.requestPreset(.twoEditors)
        let pane = try XCTUnwrap(workspace.layout.panes.last)
        for width: CGFloat in [280, 522, 1100] {
            let marker = NSView()
            let host = NSHostingView(rootView: HeaderHarness(workspace: workspace, pane: pane, marker: marker))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
                styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            host.layoutSubtreeIfNeeded()
            let content = marker.convert(marker.bounds, to: host)
            let top = host.isFlipped ? content.minY : host.bounds.height - content.maxY
            XCTAssertEqual(top, WorkspacePaneHeader.height, accuracy: 1)
            XCTAssertEqual(content.width, width, accuracy: 1)
            XCTAssertGreaterThanOrEqual(content.height, 28)
            XCTAssertTrue(host.bounds.contains(content))
            // Moving focus changes styling, never the title/separator allocation.
            workspace.recordKeyboardFocus(pane.id)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(marker.convert(marker.bounds, to: host), content)
            window.contentView = nil; window.orderOut(nil)
        }
    }
}

private struct HeaderHarness: View {
    let workspace: WorkspaceStore
    let pane: PaneInstance
    let marker: NSView
    @FocusState private var target: PaneKeyboardTarget?

    var body: some View {
        VStack(spacing: 0) {
            WorkspacePaneHeader(workspace: workspace, pane: pane, keyboardFocus: $target)
            HeaderContentMarker(view: marker).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct HeaderContentMarker: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
