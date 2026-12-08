import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGalaxyInspectorLayoutTests: XCTestCase {
    func testInspectorLastBacklinkHasReservedSpaceAboveNavigationFooter() async throws {
        let notes = (0..<45).map { index in
            MemoryGalaxyResultV2.Node(id: "note:N\(index).md", kind: .note, scope: .vault,
                label: "N\(index)", path: "N\(index).md", parentId: nil, workspaceKey: nil,
                size: 1, updatedAt: 0, referenceCount: index == 0 ? 44 : 1, parseState: .parsed)
        }
        let result = MemoryGalaxyResultV2(version: 2, snapshotId: UUID().uuidString.lowercased(), generatedAt: 0,
            status: .complete, parse: .init(eligibleDocuments: 45, parsedDocuments: 45, parsedUTF8Bytes: 45, readUTF8Bytes: 45,
                omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0)),
            inventoryComplete: true, noteCount: 45, folderCount: 0, nodes: notes,
            edges: notes.dropFirst().map { .init(id: "reference:\($0.id):\(notes[0].id)", source: $0.id, target: notes[0].id, kind: .reference) }, layout: .markdown)
        try result.validate()
        let store = NativeMemoryGalaxyStore(loader: Inspector261Loader(result))
        store.beginSelection()
        while store.phase == .loading { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.phase, .ready)
        store.displayMode = .list; store.select(notes[0].id)
        let host = NSHostingView(rootView: NativeMemoryGalaxyView(store: store, chooseVault: {}, refresh: {}, clear: {})
            .frame(width: 1000, height: 600))
        let window = NSWindow(contentRect: .init(x: 40, y: 40, width: 1000, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.title = "Fusion 261 inspector footer — synthetic data only"
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(200))
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.max { left, right in
            left.convert(left.bounds, to: host).minX < right.convert(right.bounds, to: host).minX
        })
        let document = try XCTUnwrap(scroll.documentView)
        let maxY = max(0, document.bounds.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: .init(x: 0, y: document.isFlipped ? maxY : 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        let frame = scroll.convert(scroll.bounds, to: host)
        // The footer is at the bottom of this fixed viewport. The scrollable
        // inspector must reserve its row so the last backlink cannot sit under it.
        XCTAssertGreaterThanOrEqual(host.isFlipped ? host.bounds.maxY - frame.maxY : frame.minY, 38, "Inspector scroll content overlaps the navigation footer")
        if let root = ProcessInfo.processInfo.environment["FUSION_SIDEBAR261_CAPTURES"], DisposableTestRoot.isCapturePath(root, prefix: "fusion-sidebar261-") {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: root).appendingPathComponent("inspector-footer.png"))
        }
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
@MainActor private final class Inspector261Loader: NativeMemoryGalaxyLoading {
    let result: MemoryGalaxyResultV2
    init(_ result: MemoryGalaxyResultV2) { self.result = result }
    func load(selectionGeneration: UInt64) async throws -> MemoryGalaxyResultV2 { result }
    func cancel() async {}
}
