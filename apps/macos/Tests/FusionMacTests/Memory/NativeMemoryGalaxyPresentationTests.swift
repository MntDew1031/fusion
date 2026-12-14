import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGalaxyPresentationTests: XCTestCase {
    func testStrictPayloadRejectsDuplicateUnknownAndContradictoryCounts() throws {
        let good = fixture()
        let result = try MemoryGalaxyResultV2.decode(Data(good.utf8))
        XCTAssertEqual(result.noteCount, 3)
        XCTAssertEqual(result.status, .partial)
        for bad in [
            good.replacingOccurrences(of: "\"version\":2", with: "\"version\":2,\"version\":2"),
            good.replacingOccurrences(of: "\"inventoryComplete\":true", with: "\"inventoryComplete\":true,\"extra\":1"),
            good.replacingOccurrences(of: "\"noteCount\":3", with: "\"noteCount\":4"),
            good.replacingOccurrences(of: "\"referenceCount\":1", with: "\"referenceCount\":0"),
            good.replacingOccurrences(of: "\"status\":\"partial\"", with: "\"status\":\"complete\""),
            good.replacingOccurrences(of: "\"invalidUTF8\":2", with: "\"invalidUTF8\":9223372036854775807"),
            good.replacingOccurrences(of: "\"source\":\"note:shared/Café.md\"",
                                      with: "\"source\":\"note:shared/Cafe\u{301}.md\"")
        ] {
            XCTAssertThrowsError(try MemoryGalaxyResultV2.decode(Data(bad.utf8)))
        }
    }

    func testSearchCompletenessAndStableLayout() async throws {
        let result = try MemoryGalaxyResultV2.decode(Data(fixture().utf8))
        let first = NativeMemoryGalaxyLayout(result.nodes)
        let reversed = NativeMemoryGalaxyLayout(result.nodes.reversed())
        XCTAssertEqual(first.positions, reversed.positions)
        XCTAssertEqual(first.positions.count, result.nodes.count)
        XCTAssertEqual(Set(first.positions.values).count, result.nodes.count)
        XCTAssertEqual(NativeMemoryGalaxyLayout.fnv1a32("shared"), 2_767_733_972)
        XCTAssertEqual(first.positions[Data("folder:shared".utf8)]?.x, 0)
        XCTAssertEqual(first.positions[Data("note:shared/Café.md".utf8)]?.x ?? 0, -11.0639833192, accuracy: 0.000001)
        var camera = NativeMemoryGalaxyCamera()
        camera.setZoom(100)
        XCTAssertEqual(camera.zoom, 4)
        camera.setZoom(0)
        XCTAssertEqual(camera.zoom, 0.02)
        let center = try XCTUnwrap(first.positions[Data("note:shared/Café.md".utf8)])
        let screen = camera.screen(center, size: CGSize(width: 800, height: 600))
        let world = camera.world(screen, size: CGSize(width: 800, height: 600))
        XCTAssertEqual(world.x, center.x, accuracy: 1e-12)
        XCTAssertEqual(world.y, center.y, accuracy: 1e-12)
        let store = NativeMemoryGalaxyStore(loader: FixtureGalaxyLoader(result))
        store.beginSelection()
        for _ in 0..<100 where store.phase != .ready { await Task.yield() }
        XCTAssertEqual(store.phase, .ready)
        store.search = "cafe"
        XCTAssertEqual(store.visibleNodes.map(\.path), ["shared/Café.md"])
        XCTAssertTrue(store.visibleEdges.isEmpty)
        store.search = ""
        XCTAssertEqual(store.referenceStatus(for: "note:shared/Zero.md"), "No observed links — unverified")
        store.onlyNoObservedReferences = true
        XCTAssertEqual(store.visibleNodes.filter { $0.kind == .note }.map(\.path), ["shared/Zero.md"])
    }

    func testOnlyCompleteParseMayCallObservedZeroAnOrphan() async throws {
        let complete = fixture()
            .replacingOccurrences(of: "\"status\":\"partial\"", with: "\"status\":\"complete\"")
            .replacingOccurrences(of: "\"parsedDocuments\":1", with: "\"parsedDocuments\":3")
            .replacingOccurrences(of: "\"parsedUTF8Bytes\":4", with: "\"parsedUTF8Bytes\":14")
            .replacingOccurrences(of: "\"invalidUTF8\":2", with: "\"invalidUTF8\":0")
            .replacingOccurrences(of: "\"parseState\":\"invalidUTF8\"", with: "\"parseState\":\"parsed\"")
        let result = try MemoryGalaxyResultV2.decode(Data(complete.utf8))
        let store = NativeMemoryGalaxyStore(loader: FixtureGalaxyLoader(result))
        store.beginSelection()
        for _ in 0..<100 where store.phase != .ready { await Task.yield() }
        XCTAssertEqual(store.referenceStatus(for: "note:shared/Zero.md"), "Orphan — no observed links")
        store.search = "Zero"
        XCTAssertEqual(store.referenceStatus(for: "note:shared/Café.md"), "1 observed links")
    }

    func testRefreshRemainsAvailableUntilSelectionIsCleared() async throws {
        let result = try MemoryGalaxyResultV2.decode(Data(fixture().utf8))
        let loader = FixtureGalaxyLoader(result)
        let store = NativeMemoryGalaxyStore(loader: loader)
        store.beginSelection()
        try await waitUntilReady(store)
        XCTAssertTrue(store.hasSelection)
        XCTAssertEqual(loader.loadCount, 1)
        store.refresh()
        try await waitUntilReady(store)
        XCTAssertTrue(store.hasSelection)
        XCTAssertEqual(loader.loadCount, 2)
        store.refresh()
        try await waitUntilReady(store)
        XCTAssertTrue(store.hasSelection)
        XCTAssertEqual(loader.loadCount, 3)
        store.clearSelection()
        XCTAssertFalse(store.hasSelection)
        store.refresh()
        XCTAssertEqual(loader.loadCount, 3)
        XCTAssertEqual(store.phase, .choose)
    }

    func testInspectorNeighborSelectionRevealsFilteredCrossScopeNote() async throws {
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(fixture().utf8)) as? [String: Any])
        var nodes = try XCTUnwrap(raw["nodes"] as? [[String: Any]])
        nodes.append(["id": "folder:handoffs", "kind": "scope", "scope": "handoffs",
                      "label": "Handoffs", "path": "handoffs", "referenceCount": 0])
        let noteIndex = try XCTUnwrap(nodes.firstIndex { $0["id"] as? String == "note:shared/Other.md" })
        nodes[noteIndex]["id"] = "note:handoffs/Other.md"
        nodes[noteIndex]["scope"] = "handoffs"
        nodes[noteIndex]["path"] = "handoffs/Other.md"
        nodes[noteIndex]["parentId"] = "folder:handoffs"
        raw["nodes"] = nodes
        raw["folderCount"] = 2
        var edges = try XCTUnwrap(raw["edges"] as? [[String: Any]])
        let hierarchyIndex = try XCTUnwrap(edges.firstIndex { $0["target"] as? String == "note:shared/Other.md" && $0["kind"] as? String == "hierarchy" })
        edges[hierarchyIndex]["id"] = "hierarchy:folder:handoffs:note:handoffs/Other.md"
        edges[hierarchyIndex]["source"] = "folder:handoffs"
        edges[hierarchyIndex]["target"] = "note:handoffs/Other.md"
        let referenceIndex = try XCTUnwrap(edges.firstIndex { $0["target"] as? String == "note:shared/Other.md" && $0["kind"] as? String == "reference" })
        edges[referenceIndex]["id"] = "reference:note:shared/Café.md:note:handoffs/Other.md"
        edges[referenceIndex]["target"] = "note:handoffs/Other.md"
        raw["edges"] = edges
        let result = try MemoryGalaxyResultV2.decode(JSONSerialization.data(withJSONObject: raw))
        let store = NativeMemoryGalaxyStore(loader: FixtureGalaxyLoader(result))
        store.beginSelection()
        try await waitUntilReady(store)
        XCTAssertEqual(store.phase, .ready)
        store.scopeFilter = .shared
        store.search = "Cafe"
        store.select("note:shared/Café.md")
        XCTAssertEqual(store.scopeFilter, .shared)
        XCTAssertEqual(store.search, "Cafe")
        let neighbor = try XCTUnwrap(store.neighbors(for: "note:shared/Café.md", incoming: false).first)
        store.select(neighbor.id)
        XCTAssertEqual(store.selectedID, "note:handoffs/Other.md")
        XCTAssertNil(store.scopeFilter)
        XCTAssertEqual(store.search, "")
        XCTAssertTrue(store.visibleNodes.contains { $0.id == neighbor.id })
    }

    private func waitUntilReady(_ store: NativeMemoryGalaxyStore) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while store.phase != .ready && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.phase, .ready)
    }

    func testStaleLoadCannotPublishAfterClear() async throws {
        let loader = SuspendedGalaxyLoader()
        let store = NativeMemoryGalaxyStore(loader: loader)
        let first = store.beginSelection()
        for _ in 0..<100 where !loader.started.contains(first) { await Task.yield() }
        XCTAssertTrue(loader.started.contains(first))
        store.clearSelection()
        store.search = "hidden"
        store.scopeFilter = .handoffs
        let second = store.beginSelection()
        XCTAssertEqual(store.search, "")
        XCTAssertNil(store.scopeFilter)
        for _ in 0..<100 where !loader.started.contains(second) { await Task.yield() }
        XCTAssertTrue(loader.started.contains(second))
        loader.finish(try MemoryGalaxyResultV2.decode(Data(fixture().utf8)), generation: first)
        await Task.yield()
        XCTAssertNil(store.result)
        let secondResult = try MemoryGalaxyResultV2.decode(Data(fixture().replacingOccurrences(
            of: "11111111-1111-1111-1111-111111111111", with: "22222222-2222-2222-2222-222222222222").utf8))
        loader.finish(secondResult, generation: second)
        for _ in 0..<100 where store.phase != .ready { await Task.yield() }
        XCTAssertEqual(store.result?.snapshotId, secondResult.snapshotId)
    }

    func testContentChangesCoalesceWithoutCancellingTheCurrentLoad() async throws {
        let result = try MemoryGalaxyResultV2.decode(Data(fixture().utf8))
        let loader = SuspendedGalaxyLoader()
        let store = NativeMemoryGalaxyStore(loader: loader)
        let initial = store.beginSelection()
        try await waitForLoad(initial, in: loader)
        let cancellations = loader.cancellationCount

        store.refresh(afterWrite: true)
        store.refresh(afterWrite: true)
        store.refresh(afterWrite: true)
        XCTAssertEqual(store.selectionGeneration, initial)
        XCTAssertEqual(loader.started, [initial])
        XCTAssertEqual(loader.cancellationCount, cancellations)

        loader.finish(result, generation: initial)
        let replay = initial &+ 1
        try await waitForLoad(replay, in: loader)
        XCTAssertEqual(loader.started, [initial, replay])
        loader.finish(result, generation: replay)
        try await waitUntilReady(store)
        XCTAssertEqual(store.selectionGeneration, replay)
        XCTAssertEqual(loader.started, [initial, replay])
    }

    private func waitForLoad(_ generation: UInt64, in loader: SuspendedGalaxyLoader) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !loader.started.contains(generation) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try XCTUnwrap(loader.started.first { $0 == generation }, "Expected load \(generation)")
    }

    func testHostedPartialViewRendersNarrowAndWideInBothAppearances() async throws {
        let result = try MemoryGalaxyResultV2.decode(Data(fixture().utf8))
        let store = NativeMemoryGalaxyStore(loader: FixtureGalaxyLoader(result))
        store.beginSelection()
        for _ in 0..<100 where store.phase != .ready { await Task.yield() }
        XCTAssertEqual(store.phase, .ready)
        store.select("note:shared/Café.md")
        let captureRoot: URL? = {
            guard let value = ProcessInfo.processInfo.environment["FUSION_GALAXY_CAPTURES"],
                  DisposableTestRoot.isCapturePath(value, prefix: "fusion-galaxy-") else { return nil }
            return URL(fileURLWithPath: value)
        }()
        if let captureRoot { try FileManager.default.createDirectory(at: captureRoot, withIntermediateDirectories: true) }
        for width in [570, 1000] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let host = NSHostingView(rootView: NativeMemoryGalaxyView(store: store,
                    chooseVault: {}, refresh: {}, clear: {}).frame(width: CGFloat(width), height: 700))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(width), height: 700),
                    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                window.makeKeyAndOrderFront(nil)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.bounds.width, CGFloat(width))
                XCTAssertGreaterThan(store.camera.zoom, 0.8, "A settled four-node graph should fit the visible canvas")
                XCTAssertEqual(store.result?.status, .partial)
                XCTAssertEqual(store.selectedNode?.path, "shared/Café.md")
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                if let captureRoot {
                    let name = "galaxy-\(width)-\(appearance.rawValue).png"
                    try XCTUnwrap(image.representation(using: .png, properties: [:]))
                        .write(to: captureRoot.appendingPathComponent(name))
                }
                window.orderOut(nil)
                window.close()
            }
        }
    }

    private func fixture() -> String {
        """
        {"version":2,"layout":"fusion","skipped":{"hiddenEntries":0,"nodeModules":0,"symlinks":0,"hardLinkedMarkdown":0,"nonMarkdownFiles":0,"unsupportedEntries":0},"unresolvedLinks":0,"snapshotId":"11111111-1111-1111-1111-111111111111","generatedAt":1,"status":"partial","parse":{"eligibleDocuments":3,"parsedDocuments":1,"parsedUTF8Bytes":4,"readUTF8Bytes":14,"omitted":{"documentLimit":0,"byteLimit":0,"fileTooLarge":0,"invalidUTF8":2}},"inventoryComplete":true,"noteCount":3,"folderCount":1,"nodes":[{"id":"folder:shared","kind":"scope","scope":"shared","label":"Shared","path":"shared","referenceCount":0},{"id":"note:shared/Café.md","kind":"note","scope":"shared","label":"Café","path":"shared/Café.md","parentId":"folder:shared","size":4,"updatedAt":1,"referenceCount":1,"parseState":"parsed"},{"id":"note:shared/Other.md","kind":"note","scope":"shared","label":"Other","path":"shared/Other.md","parentId":"folder:shared","size":5,"updatedAt":1,"referenceCount":1,"parseState":"invalidUTF8"},{"id":"note:shared/Zero.md","kind":"note","scope":"shared","label":"Zero","path":"shared/Zero.md","parentId":"folder:shared","size":5,"updatedAt":1,"referenceCount":0,"parseState":"invalidUTF8"}],"edges":[{"id":"hierarchy:folder:shared:note:shared/Café.md","source":"folder:shared","target":"note:shared/Café.md","kind":"hierarchy"},{"id":"hierarchy:folder:shared:note:shared/Other.md","source":"folder:shared","target":"note:shared/Other.md","kind":"hierarchy"},{"id":"hierarchy:folder:shared:note:shared/Zero.md","source":"folder:shared","target":"note:shared/Zero.md","kind":"hierarchy"},{"id":"reference:note:shared/Café.md:note:shared/Other.md","source":"note:shared/Café.md","target":"note:shared/Other.md","kind":"reference"}]}
        """
    }
}

@MainActor private final class FixtureGalaxyLoader: NativeMemoryGalaxyLoading {
    let result: MemoryGalaxyResultV2
    private(set) var loadCount = 0
    init(_ result: MemoryGalaxyResultV2) { self.result = result }
    func load(selectionGeneration: UInt64) async throws -> MemoryGalaxyResultV2 {
        loadCount += 1
        return result
    }
    func cancel() async {}
}

@MainActor private final class SuspendedGalaxyLoader: NativeMemoryGalaxyLoading {
    private(set) var started = Set<UInt64>()
    private(set) var cancellationCount = 0
    private var continuations = [UInt64: CheckedContinuation<MemoryGalaxyResultV2, Error>]()
    func load(selectionGeneration: UInt64) async throws -> MemoryGalaxyResultV2 {
        try await withCheckedThrowingContinuation {
            continuations[selectionGeneration] = $0
            started.insert(selectionGeneration)
        }
    }
    func cancel() async { cancellationCount += 1 }
    func finish(_ result: MemoryGalaxyResultV2, generation: UInt64) {
        continuations.removeValue(forKey: generation)?.resume(returning: result)
    }
}
