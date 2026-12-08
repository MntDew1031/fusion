import AppKit
import Foundation
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Opt-in hosted Explorer evidence from a disposable project; no app or account bootstrap.
@MainActor
final class ProjectTreeVisualTests: XCTestCase {
    func testCompactAndWideExplorerSearchCaptures() async throws {
        guard let directory = ProcessInfo.processInfo.environment["FUSION_EXPLORER_CAPTURES"],
              DisposableTestRoot.isCapturePath(directory, prefix: "fusion-explorer-") else {
            throw XCTSkip("Opt-in disposable Explorer captures")
        }
        _ = NSApplication.shared
        let output = URL(fileURLWithPath: directory)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let fixture = try ProjectDirectoryFixture()
        defer { try? fixture.remove() }
        let selectedRoot = fixture.root.appendingPathComponent("Project With Spaces", isDirectory: true)
        let nestedFile = selectedRoot.appendingPathComponent("Sources/Nested Folder/hello world.swift")
        try FileManager.default.createDirectory(at: nestedFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("synthetic".utf8).write(to: nestedFile)
        let displayPath = ProjectDisplayPath.capture(selectedRoot)

        for (name, width) in [("compact", CGFloat(280)), ("wide", CGFloat(440))] {
            let projects = ProjectSearchTestWindow(metadataRoot: fixture.root.appendingPathComponent("grants-\(name)"))
            let paneID = UUID()
            let tree = try await projects.open(root: selectedRoot, paneID: paneID)
            for directory in ["Sources", "Nested Folder"] {
                let entry = try XCTUnwrap(tree.visibleRows.first { $0.entry.displayName == directory }?.entry)
                XCTAssertTrue(tree.expand(entry))
                await tree.waitForPendingRequests()
            }
            let expected = ProjectRepositorySearch.Hit(entry: try XCTUnwrap(tree.loadedRegularFiles.first))
            let discovery = try XCTUnwrap(projects.owner.makeQuickOpenDiscovery(paneID: paneID, purpose: .explorer))
            let view = ProjectTreeView(tree: tree, title: "Project With Spaces", rootPath: displayPath,
                makeDiscovery: { discovery }, onChooseFolder: {}, onShowHidden: { _ in }, onFocus: {},
                canReadFile: true, onReadFile: { _ in }, onReadDiscoveredFile: { _, _ in })
                .frame(width: width, height: 420)
                .background(Spectrum.surface)
                .environment(\.colorScheme, .dark)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 420),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(150))
            try capture(host, at: output.appendingPathComponent("\(name)-header.png"))

            let field = try XCTUnwrap(findSearchField(in: host))
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.insertText("hello")
            for _ in 0..<80 {
                if discovery.contains(expected) { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertTrue(discovery.contains(expected), "Typing must produce a verified result from the bounded name scanner")
            await discovery.waitForScan()
            try capture(host, at: output.appendingPathComponent("\(name)-results.png"))

            window.contentView = nil
            window.close()
            await projects.close()
            XCTAssertEqual(projects.budget.snapshot().reservations, 0)
        }
    }

    private func findSearchField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.placeholderString == "Search project…" { return field }
        for child in view.subviews {
            if let field = findSearchField(in: child) { return field }
        }
        return nil
    }

    private func capture(_ host: NSView, at url: URL) throws {
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url, options: .atomic)
    }
}
