import AppKit
import Foundation
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGalaxyMarkdownPresentationTests: XCTestCase {
    func testGraphClickOpensWritableNoteAndPreservesReadOnlySelection() async throws {
        let store = NativeMemoryGalaxyStore(loader: MarkdownPresentationLoader(try graph(notes: 2, folders: 2, root: "shared")))
        store.beginSelection()
        try await ready(store)
        let note = try XCTUnwrap(store.result?.nodes.first { $0.kind == .note })
        let folder = try XCTUnwrap(store.result?.nodes.first { $0.kind == .folder })
        var opened: [String] = []
        let writable = NativeMemoryGalaxyView(store: store, chooseVault: {}, refresh: {}, clear: {},
            openNote: { opened.append($0) }, opensNotesInVault: true)
        writable.graphSelect(folder.id)
        XCTAssertTrue(opened.isEmpty)
        writable.graphSelect(note.id)
        XCTAssertEqual(opened, [note.path])
        XCTAssertEqual(store.selectedNode?.byteID, note.byteID)
        let readOnly = NativeMemoryGalaxyView(store: store, chooseVault: {}, refresh: {}, clear: {},
            openNote: { opened.append($0) })
        readOnly.graphSelect(note.id)
        XCTAssertEqual(opened, [note.path])
        XCTAssertEqual(store.selectedNode?.byteID, note.byteID)
    }

    func testWritablePlainMarkdownGraphSelectionDoesNotTryToOpenVaultEditor() async throws {
        let store = NativeMemoryGalaxyStore(loader: MarkdownPresentationLoader(try graph(notes: 2, folders: 2)))
        store.beginSelection()
        try await ready(store)
        let note = try XCTUnwrap(store.result?.nodes.first { $0.kind == .note })
        var opened: [String] = []
        let view = NativeMemoryGalaxyView(store: store, chooseVault: {}, refresh: {}, clear: {},
            openNote: { opened.append($0) }, opensNotesInVault: true)
        view.graphSelect(note.id)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(store.selectedNode?.byteID, note.byteID)
    }

    func testRecoveryNoticeKeepsIntrinsicHeightAndGalaxyFillsRemainingArea() async throws {
        let store = NativeMemoryGalaxyStore(loader: MarkdownPresentationLoader(try graph(notes: 3, folders: 2)))
        store.displayMode = .graph
        store.setVaultPath("/private/tmp/Synthetic Markdown Library")
        store.beginSelection()
        try await ready(store)
        for width in [570, 1000] {
            let frames = GalaxyLayoutFrames()
            let view = WorkspaceDestinationStack {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Other workspaces have retained editor recovery. Choose a workspace to review its saved copies.")
                    HStack { Button("Retry") {}; Button("Review") {}; Button("Discard") {} }
                }.padding(10)
                    .background(GeometryReader { proxy in
                        Color.clear.onAppear { frames.notice = proxy.frame(in: .named("detail")) }
                    })
            } content: {
                NativeMemoryGalaxyView(store: store, chooseVault: {}, refresh: {}, clear: {})
                    .background(GeometryReader { proxy in
                        Color.clear.onAppear { frames.content = proxy.frame(in: .named("detail")) }
                    })
            }.coordinateSpace(name: "detail")
                .frame(width: CGFloat(width), height: 700)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(width), height: 700),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Fusion 260 synthetic Galaxy layout — no user data"
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(frames.notice.height, 30)
            XCTAssertLessThan(frames.notice.height, 150)
            XCTAssertEqual(frames.content.minY, frames.notice.maxY, accuracy: 1)
            XCTAssertEqual(frames.content.height + frames.notice.height, 700, accuracy: 1)
            XCTAssertGreaterThan(frames.content.height, 550)
            window.orderOut(nil); window.close()
        }
    }

    func test3100PhysicalNodesLoadOffMainAndRenderAtNarrowAndWideSizes() async throws {
        let result = try graph(notes: 1850, folders: 1250, referencesPerNote: 4)
        let store = NativeMemoryGalaxyStore(loader: MarkdownPresentationLoader(result))
        store.displayMode = .graph
        store.setVaultPath("/private/tmp/Synthetic Markdown Library")
        let start = ContinuousClock.now
        store.beginSelection()
        var ticks = 0, maximumGap = 0.0
        var previous = ContinuousClock.now
        while store.phase == .loading, start.duration(to: .now) < .seconds(5) {
            try await Task.sleep(for: .milliseconds(5))
            let now = ContinuousClock.now
            maximumGap = max(maximumGap, seconds(previous.duration(to: now)))
            previous = now; ticks += 1
        }
        XCTAssertEqual(store.phase, .ready)
        XCTAssertGreaterThan(ticks, 0)
        XCTAssertLessThan(maximumGap, 0.25, "Graph validation/indexing must leave the main event loop responsive")
        XCTAssertEqual(store.visibleNodes.count, 3100)
        XCTAssertEqual(store.layout.positions.count, 3100)
        XCTAssertEqual(store.referenceLinkCount, 7400)
        var renders: [[String: Double]] = []
        var maximumHostedGap = 0.0, hostedTicks = 0
        for width in [570, 1000] {
            store.select(nil)
            let setupStart = ContinuousClock.now
            let host = NSHostingView(rootView: NativeMemoryGalaxyView(store: store,
                chooseVault: {}, refresh: {}, clear: {}).frame(width: CGFloat(width), height: 700))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(width), height: 700),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "Fusion 260 synthetic 3100-node Galaxy — no user data"
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let setupSeconds = seconds(setupStart.duration(to: .now))
            let probe = GalaxyMainLoopProbe()
            let sentinel = Task { @MainActor in
                var last = ContinuousClock.now
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
                    let now = ContinuousClock.now
                    probe.maximumGap = max(probe.maximumGap, seconds(last.duration(to: now)))
                    probe.ticks += 1; last = now
                }
            }
            while probe.ticks == 0 { try await Task.sleep(for: .milliseconds(1)) }
            store.search = "Note0001"
            XCTAssertEqual(store.visibleNodes.filter { $0.kind == .note }.count, 1)
            try await Task.sleep(for: .milliseconds(20))
            store.search = ""
            try await Task.sleep(for: .milliseconds(20))
            store.select("note:Notes/f0001/Note0001.md")
            try await Task.sleep(for: .milliseconds(100))
            store.camera.setZoom(store.camera.zoom * 1.1)
            store.camera.offsetX += 10
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            let renderStart = ContinuousClock.now
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            renders.append(["width": Double(width), "setupSeconds": setupSeconds, "bitmapSeconds": seconds(renderStart.duration(to: .now))])
            if let path = ProcessInfo.processInfo.environment["FUSION_GALAXY260_CAPTURES"],
               DisposableTestRoot.isCapturePath(path, prefix: "fusion-galaxy260-captures-") {
                let root = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try XCTUnwrap(image.representation(using: .png, properties: [:]))
                    .write(to: root.appendingPathComponent("galaxy3100-\(width).png"))
            }
            try await Task.sleep(for: .milliseconds(10))
            sentinel.cancel()
            XCTAssertGreaterThan(probe.ticks, 0)
            XCTAssertLessThan(probe.maximumGap, 0.25, "Hosted selection/search/pan/zoom and bitmap rendering must remain responsive")
            maximumHostedGap = max(maximumHostedGap, probe.maximumGap); hostedTicks += probe.ticks
            window.orderOut(nil); window.close()
        }
        let metrics: [String: Any] = ["kind": "synthetic-native-3100-node-render", "notes": 1850, "folders": 1250,
            "referenceEdges": store.referenceLinkCount,
            "loadSeconds": seconds(start.duration(to: previous)), "eventLoopTicks": ticks,
            "maximumSampledMainLoopGapSeconds": maximumGap,
            "hostedMainLoopTicks": hostedTicks, "maximumHostedMainLoopGapSeconds": maximumHostedGap, "renders": renders]
        print("GALAXY260-PRESENTATION-METRICS: " + String(decoding: try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]), as: UTF8.self))
        store.search = "Note0001"
        XCTAssertEqual(store.visibleNodes.filter { $0.kind == .note }.count, 1)
        store.scopeFilter = nil; store.search = ""
        XCTAssertEqual(store.visibleNodes.count, 3100)
    }

    func testNoteActionRechecksSelectionForgetRetirementAndCancellationBeforeHandoff() async throws {
        for invalidation in 0..<4 {
            var current = true, handoffs = 0
            let pending = Task {
                try await NativeMemoryGalaxyNoteAction.perform(validate: {
                    try await Task.sleep(for: .milliseconds(50))
                    return URL(fileURLWithPath: "/private/tmp/Synthetic Vault/Note.md")
                }, isCurrent: { current }, handoff: { _ in handoffs += 1; return true })
            }
            await Task.yield()
            // Selection change, Forget and retirement each make this same final authority predicate false.
            if invalidation == 3 { pending.cancel() } else { current = false }
            do { _ = try await pending.value; XCTFail("Invalidated action reached OS handoff") } catch {}
            XCTAssertEqual(handoffs, 0)
        }
        var handoffs = 0
        let opened = try await NativeMemoryGalaxyNoteAction.perform(validate: {
            URL(fileURLWithPath: "/private/tmp/Synthetic Vault/Note.md")
        }, isCurrent: { true }, handoff: { _ in handoffs += 1; return true })
        XCTAssertTrue(opened); XCTAssertEqual(handoffs, 1)
    }

    func testOverviewDotsScaleWithoutGrowingIntoAnOpaqueCluster() {
        var camera = NativeMemoryGalaxyCamera()
        XCTAssertEqual(camera.nodeRadius(isNote: true), 6)
        camera.setZoom(0.08)
        XCTAssertLessThan(camera.nodeRadius(isNote: true), 1)
        XCTAssertLessThan(camera.nodeRadius(isNote: false), 1)
        camera.setZoom(4)
        XCTAssertEqual(camera.nodeRadius(isNote: false), 9)
    }

    func testByteExactSelectionAndPhysicalGroupsSurviveCanonicalAliases() async throws {
        let first = "Notes/Café.md", second = "Notes/Cafe\u{301}.md"
        let folder = MemoryGalaxyResultV2.Node(id: "folder:Notes", kind: .folder, scope: .vault,
            label: "Notes", path: "Notes", parentId: nil, workspaceKey: nil, size: nil, updatedAt: nil, referenceCount: 0, parseState: nil)
        let notes = [first, second].map { path in MemoryGalaxyResultV2.Node(id: "note:\(path)", kind: .note, scope: .vault,
            label: String((path as NSString).lastPathComponent.dropLast(3)), path: path, parentId: "folder:Notes", workspaceKey: nil,
            size: 0, updatedAt: 0, referenceCount: 0, parseState: .parsed) }
        let result = MemoryGalaxyResultV2(version: 2, snapshotId: UUID().uuidString.lowercased(), generatedAt: 0,
            status: .complete, parse: .init(eligibleDocuments: 2, parsedDocuments: 2, parsedUTF8Bytes: 0, readUTF8Bytes: 0,
                omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0)),
            inventoryComplete: true, noteCount: 2, folderCount: 1, nodes: [folder] + notes,
            edges: notes.map { .init(id: "hierarchy:folder:Notes:\($0.id)", source: "folder:Notes", target: $0.id, kind: .hierarchy) },
            layout: .markdown)
        let store = NativeMemoryGalaxyStore(loader: MarkdownPresentationLoader(result)); store.beginSelection(); try await ready(store)
        store.select("note:\(first)"); let old = store.selectedWireID
        store.select("note:\(second)")
        XCTAssertNotEqual(store.selectedWireID, old)
        XCTAssertEqual(store.selectedNode?.byteID, Data("note:\(second)".utf8))
        XCTAssertEqual(store.layout.positions.count, 3)
    }

    private func ready(_ store: NativeMemoryGalaxyStore) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.phase == .loading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.phase, .ready)
    }

    private func graph(notes: Int, folders: Int, referencesPerNote: Int = 0, root: String = "Notes") throws -> MemoryGalaxyResultV2 {
        let referenceDegree = min(referencesPerNote, max(0, notes - 1))
        var noteIDs: [String] = []
        var nodes: [MemoryGalaxyResultV2.Node] = [], edges: [MemoryGalaxyResultV2.Edge] = []
        for index in 0..<folders {
            let path = index == 0 ? root : root + String(format: "/f%04d", index - 1)
            let parent = index == 0 ? nil : "folder:\(root)"
            nodes.append(.init(id: "folder:\(path)", kind: root == "shared" && index == 0 ? .scope : .folder,
                scope: root == "shared" ? .shared : .vault,
                label: root == "shared" && index == 0 ? "Shared" : (path as NSString).lastPathComponent,
                path: path, parentId: parent, workspaceKey: nil,
                size: nil, updatedAt: nil, referenceCount: 0, parseState: nil))
            if let parent { edges.append(.init(id: "hierarchy:\(parent):folder:\(path)", source: parent, target: "folder:\(path)", kind: .hierarchy)) }
        }
        for index in 0..<notes {
            let parent = root + String(format: "/f%04d", index % max(1, folders - 1))
            let path = parent + String(format: "/Note%04d.md", index)
            let id = "note:\(path)"
            noteIDs.append(id)
            nodes.append(.init(id: id, kind: .note, scope: root == "shared" ? .shared : .vault,
                label: String(format: "Note%04d", index), path: path,
                parentId: "folder:\(parent)", workspaceKey: nil, size: 0, updatedAt: 0, referenceCount: 2 * referenceDegree, parseState: .parsed))
            edges.append(.init(id: "hierarchy:folder:\(parent):\(id)", source: "folder:\(parent)", target: id, kind: .hierarchy))
        }
        if referenceDegree > 0 {
            for index in noteIDs.indices {
                for distance in 1...referenceDegree {
                    let source = noteIDs[index], target = noteIDs[(index + distance) % notes]
                    edges.append(.init(id: "reference:\(source):\(target)", source: source, target: target, kind: .reference))
                }
            }
        }
        return .init(version: 2, snapshotId: UUID().uuidString.lowercased(), generatedAt: 0,
            status: .complete, parse: .init(eligibleDocuments: notes, parsedDocuments: notes, parsedUTF8Bytes: 0, readUTF8Bytes: 0,
                omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0)), inventoryComplete: true,
            noteCount: notes, folderCount: folders, nodes: nodes, edges: edges, layout: root == "shared" ? .fusion : .markdown)
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

@MainActor @Observable private final class GalaxyLayoutFrames {
    var notice = CGRect.zero
    var content = CGRect.zero
}

@MainActor private final class MarkdownPresentationLoader: NativeMemoryGalaxyLoading {
    let result: MemoryGalaxyResultV2
    init(_ result: MemoryGalaxyResultV2) { self.result = result }
    func load(selectionGeneration: UInt64) async throws -> MemoryGalaxyResultV2 {
        try await Task.sleep(for: .milliseconds(5)); return result
    }
    func cancel() async {}
}

@MainActor private final class GalaxyMainLoopProbe {
    var ticks = 0
    var maximumGap = 0.0
}
