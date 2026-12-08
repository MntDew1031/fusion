import AppKit
import FusionCore
import SceneKit
import simd
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGalaxy3DHostedTests: XCTestCase {
    func testHosted3200NoteGraphRendersBatchedGeometryAndRotates() async throws {
        let result = try galaxy261Fixture(notes: 3200)
        _ = try await Galaxy261HostedProof.observe(result, name: "synthetic-3200")
    }

    func testTwoThousandLinkedFilesOpenAndRenderWhilePanningAndZooming() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let fixture = URL(fileURLWithPath: "/private/tmp/fusion-galaxy321-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        for group in 0..<20 {
            let folder = fixture.appendingPathComponent("shared/Group-\(group)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for note in 0..<100 {
                try Data("[Next](Note-\((note + 1) % 100).md)\n".utf8)
                    .write(to: folder.appendingPathComponent("Note-\(note).md"))
            }
        }
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repo.deleteLastPathComponent() }
        let locator = StaticNativeRuntimeExecutableLocator(location: .init(
            executableURL: NativeMemoryFixtureNode.executableURL,
            arguments: ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
                        "--import=./scripts/register-ts-test-loader.mjs", "apps/macos/Runtime/cli.ts"],
            currentDirectoryURL: repo))
        let session = NativeMemoryGalaxySession(profileID: LocalProfileID(), windowID: UUID(),
            runtime: NativeMemoryGalaxyRuntime(locator: locator))
        let store = NativeMemoryGalaxyStore(loader: session)
        let host = NSHostingView(rootView: NativeMemoryGalaxy3DView(store: store, reduceMotionOverride: false)
            .frame(width: 900, height: 600))
        let window = NSWindow(contentRect: .init(x: 40, y: 40, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }

        let start = ContinuousClock.now
        try await session.select(fixture, vaultTypes: true)
        store.beginSelection()
        func scene() -> NativeMemoryGalaxy3DSceneKitView? {
            galaxy261Descendants(host).compactMap { $0 as? NativeMemoryGalaxy3DSceneKitView }.first
        }
        try await galaxy261Until(timeout: .seconds(10)) { scene()?.hitIDs.count == 2_000 }
        let openSeconds = galaxy261Seconds(start.duration(to: .now))
        XCTAssertLessThanOrEqual(openSeconds, 10)
        XCTAssertEqual(store.result?.noteCount, 2_000)
        XCTAssertEqual(store.result?.folderCount, 21)
        XCTAssertEqual(store.referenceLinkCount, 2_000)
        let view = try XCTUnwrap(scene())
        let sampler = try XCTUnwrap(view.delegate as? NativeMemoryGalaxy3DFrameSampler)
        try await galaxy261Until(timeout: .seconds(25)) { store.layout3DCache != nil }
        let settledSeconds = galaxy261Seconds(start.duration(to: .now))
        sampler.beginCapture()
        defer { _ = sampler.endCapture() }
        let interaction = ContinuousClock.now
        var moves = 0
        while interaction.duration(to: .now) < .seconds(3) {
            view.pan(deltaX: moves.isMultiple(of: 2) ? 2 : -2, deltaY: 0.3)
            view.zoom(delta: moves.isMultiple(of: 2) ? 1 : -1)
            moves += 1
            try await Task.sleep(for: .milliseconds(16))
        }
        let windowSeconds = galaxy261Seconds(interaction.duration(to: .now))
        let capture = sampler.endCapture()
        XCTAssertFalse(capture.overflowed, "The full three-second frame distribution exceeded the 2,048-sample capture capacity")
        let frames = try XCTUnwrap(Galaxy322FrameCapture.measure(capture.times, windowSeconds: windowSeconds))
        XCTAssertGreaterThan(moves, 30)
        XCTAssertGreaterThanOrEqual(frames.coverage, 0.9, "Rendered-frame samples must cover the three-second interaction")
        XCTAssertGreaterThanOrEqual(frames.meanFPS, 30, "Pan and zoom must meet the existing 30 fps interaction floor")
        let metrics: [String: Any] = [
            "notes": 2_000, "openSeconds": openSeconds, "settledSeconds": settledSeconds,
            "windowSeconds": windowSeconds, "coveredSeconds": frames.coveredSeconds,
            "coverage": frames.coverage, "samples": Double(frames.samples),
            "intervals": Double(frames.intervals), "frameIntervalsMilliseconds": frames.frameIntervalsMilliseconds,
            "meanFrameMilliseconds": frames.meanMilliseconds,
            "p95FrameMilliseconds": frames.p95Milliseconds, "meanFPS": frames.meanFPS,
            "moves": Double(moves)
        ]
        print("GALAXY322-SCALE " + String(decoding: try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]), as: UTF8.self))
        await session.clearSelection()
        let drained = await session.cleanup()
        XCTAssertTrue(drained)
    }

    func testReplacingAndForgettingAnArrangingGraphCannotPublishItsLayoutCache() async throws {
        let first = try galaxy261Fixture(notes: 3200)
        let next = try galaxy261Fixture(notes: 8)
        let loader = Galaxy261HostedLoader(first)
        let store = NativeMemoryGalaxyStore(loader: loader)
        let host = NSHostingView(rootView: NativeMemoryGalaxy3DView(store: store).frame(width: 800, height: 600))
        let window = NSWindow(contentRect: .init(x: 40, y: 40, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        store.beginSelection()
        try await galaxy261Until { store.phase == .ready }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(store.layout3DCache, "Long arrangement must actually still be pending")
        loader.result = next; store.beginSelection()
        try await galaxy261Until { store.layout3DCache?.snapshotID == next.snapshotId }
        XCTAssertEqual(store.layout3DCache?.layout.positions.count, next.nodes.count)
        loader.result = first; store.beginSelection()
        try await galaxy261Until { store.phase == .ready }
        try await Task.sleep(for: .milliseconds(150))
        store.clearSelection()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(store.result); XCTAssertNil(store.layout3DCache)
    }

    func testReduceMotionKeepsSelected3DWithoutChangingUserSettings() throws {
        let store = NativeMemoryGalaxyStore(loader: Galaxy261HostedLoader(try galaxy261Fixture(notes: 8)))
        XCTAssertEqual(store.displayMode, .graph3D)
        XCTAssertEqual(store.effectiveDisplayMode(reduceMotion: true), .graph3D)
        XCTAssertEqual(store.effectiveDisplayMode(reduceMotion: false), .graph3D)
        store.displayMode = .list
        XCTAssertEqual(store.effectiveDisplayMode(reduceMotion: true), .list)
    }

    func testFullWindowFrameCaptureIncludesSamplesOlderThanLast120Frames() throws {
        var samples = [0.0]
        var time = 0.0
        for index in 0..<200 {
            time += index < 20 ? 0.04 : 0.01
            samples.append(time)
        }
        let result = try XCTUnwrap(Galaxy322FrameCapture.measure(samples, windowSeconds: time))
        XCTAssertEqual(result.samples, 201)
        XCTAssertEqual(result.intervals, 200)
        XCTAssertEqual(result.frameIntervalsMilliseconds.count, 200)
        XCTAssertEqual(result.coverage, 1, accuracy: 0.000_001)
        XCTAssertEqual(result.meanMilliseconds, 13, accuracy: 0.000_001)
        XCTAssertEqual(result.p95Milliseconds, 40, accuracy: 0.000_001)
    }

    func testForcePresetsChangeNormalizedMeanReferenceLinkSpacing() throws {
        let result = try galaxy261Fixture(notes: 8)
        let means = try NativeMemoryGalaxy3DLayout.ForceSpacing.allCases.map { preset in
            let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: result.nodes, edges: result.edges,
                spacing: preset, includePreviews: false)
            let distances = try layout.referencePairs.map { pair in
                Double(simd_distance(try XCTUnwrap(layout.positions[layout.orderedIDs[pair.0]]),
                    try XCTUnwrap(layout.positions[layout.orderedIDs[pair.1]])))
            }
            XCTAssertEqual(distances.count, 8)
            return distances.reduce(0, +) / Double(distances.count)
        }
        let compact = means[0], balanced = means[1], spread = means[2]
        XCTAssertGreaterThan(compact, 0)
        XCTAssertLessThan(compact, balanced)
        XCTAssertLessThan(balanced, spread)
        let receipt = ["Compact": 1, "Balanced": balanced / compact, "Spread": spread / compact]
        print("GALAXY322-FORCE normalizedMeanReferenceLinkSpacing=" +
            String(decoding: try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]), as: UTF8.self))
    }

    func testReduceMotionRestartRevokesOldPreviewsAndPublishesOnlyFinal() async throws {
        let store = NativeMemoryGalaxyStore(loader: Galaxy261HostedLoader(try galaxy261Fixture(notes: 900)))
        let host = NSHostingView(rootView: NativeMemoryGalaxy3DView(store: store, reduceMotionOverride: false)
            .frame(width: 800, height: 600))
        let window = NSWindow(contentRect: .init(x: 40, y: 40, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        store.beginSelection()
        try await galaxy261Until { store.phase == .ready }
        try await galaxy261Until(timeout: .seconds(15)) {
            galaxy261Descendants(host).compactMap { $0 as? NativeMemoryGalaxy3DSceneKitView }
                .contains { $0.layoutTick >= 10 && $0.layoutTick < 300 }
        }
        host.rootView = NativeMemoryGalaxy3DView(store: store, reduceMotionOverride: true)
            .frame(width: 800, height: 600)
        try await galaxy261Until { galaxy261Descendants(host).allSatisfy { !($0 is NativeMemoryGalaxy3DSceneKitView) } }
        let end = ContinuousClock.now.advanced(by: .seconds(25))
        while store.layout3DCache == nil && ContinuousClock.now < end {
            XCTAssertFalse(galaxy261Descendants(host).contains { $0 is NativeMemoryGalaxy3DSceneKitView },
                "Reduced-motion rerun published an intermediate layout")
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(store.layout3DCache?.layout.tick, 300)
        try await galaxy261Until {
            galaxy261Descendants(host).compactMap { $0 as? NativeMemoryGalaxy3DSceneKitView }
                .contains { $0.layoutTick == 300 }
        }
        XCTAssertEqual(store.displayMode, .graph3D)
    }

}

/// This is a real SceneKit hosted view, not a normal app or pointer/keyboard acceptance claim.
@MainActor enum Galaxy261HostedProof {
    static func observe(_ result: MemoryGalaxyResultV2, name: String) async throws -> [String: Double] {
        let store = NativeMemoryGalaxyStore(loader: Galaxy261HostedLoader(result))
        store.beginSelection(); try await galaxy261Until { store.phase == .ready }
        let host = NSHostingView(rootView: NativeMemoryGalaxyView(store: store, chooseVault: {}, refresh: {}, clear: {})
            .frame(width: 1200, height: 820))
        let window = NSWindow(contentRect: .init(x: 40, y: 40, width: 1200, height: 820), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.title = "Fusion 261 hosted 3D — \(name)"; window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        let start = ContinuousClock.now
        try await galaxy261Until(timeout: .seconds(20)) { store.layout3DCache != nil }
        let layoutTime = galaxy261Seconds(start.duration(to: .now))
        try await Task.sleep(for: .milliseconds(200))
        let view = try XCTUnwrap(galaxy261Descendants(host).compactMap { $0 as? NativeMemoryGalaxy3DSceneKitView }.first)
        let sampler = try XCTUnwrap(view.delegate as? NativeMemoryGalaxy3DFrameSampler)
        XCTAssertEqual(view.scene?.rootNode.childNodes.count, 3)
        XCTAssertEqual(view.pointNode?.geometry?.elements.reduce(0) { $0 + $1.primitiveCount }, result.noteCount)
        XCTAssertEqual(view.pointNode?.geometry?.elements.count, 4)
        sampler.reset()
        let rotationStart = ContinuousClock.now
        var orbitUpdates = 0
        while rotationStart.duration(to: .now) < .seconds(3) {
            view.orbit(deltaX: 2, deltaY: 0.2); orbitUpdates += 1
            try await Task.sleep(for: .milliseconds(16))
        }
        let measuredFPS = sampler.fps
        XCTAssertGreaterThan(orbitUpdates, 30)
        XCTAssertGreaterThanOrEqual(measuredFPS, 30, "Actual hosted rendered-frame rate while orbiting is below the required minimum")
        let metrics = ["layoutSeconds": layoutTime, "renderedFramesPerSecond": measuredFPS, "orbitUpdates": Double(orbitUpdates), "notes": Double(result.noteCount)]
        print("GALAXY261-RENDER-\(name): " + String(decoding: try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys]), as: UTF8.self))
        let snapshot = view.snapshot()
        let bitmap = try XCTUnwrap(snapshot.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        if name == "synthetic-3200" {
            var brightBounds = NSRect.null, coloredSamples = 0
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                    guard let tint = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    let high = max(tint.redComponent, tint.greenComponent, tint.blueComponent)
                    let low = min(tint.redComponent, tint.greenComponent, tint.blueComponent)
                    if high > 0.18 {
                        brightBounds = brightBounds.union(NSRect(x: x, y: y, width: 1, height: 1))
                        if high - low > 0.08 { coloredSamples += 1 }
                    }
                }
            }
            XCTAssertGreaterThan(brightBounds.width, Double(bitmap.pixelsWide) * 0.25, "Initial framing collapsed the graph into a tiny ball")
            XCTAssertGreaterThan(coloredSamples, 10, "Rendered folder colors were lost to white emission")
            store.showFolders = true
            try await galaxy261Until { view.showFolders }
            XCTAssertEqual(view.pointNode?.geometry?.elements.reduce(0) { $0 + $1.primitiveCount }, result.nodes.count)
            store.showFolders = false; store.showReferences = false
            try await galaxy261Until { !view.showReferences }
            XCTAssertEqual(view.lineNode?.geometry?.elements.first?.primitiveCount, 0)
            store.showReferences = true
            try await galaxy261Until { view.showReferences }
            let target = try XCTUnwrap(view.hitPositions.enumerated().first { _, point in
                let p = view.projectPoint(SCNVector3(point.x, point.y, point.z))
                return p.z > 0 && p.z < 1 && p.x > 20 && p.x < view.bounds.width - 20 && p.y > 20 && p.y < view.bounds.height - 20
            })
            let projected = view.projectPoint(SCNVector3(target.element.x, target.element.y, target.element.z))
            let location = view.convert(.init(x: projected.x, y: projected.y), to: nil)
            let down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            let up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: location, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
            view.mouseMoved(with: down)
            XCTAssertNotNil(view.toolTip)
            view.mouseDown(with: down); view.mouseUp(with: up)
            try await galaxy261Until { store.selectedID != nil }
            XCTAssertNotNil(store.selectedNode)
            try await galaxy261Until { view.selectedBytes != nil }
        }
        if let root = ProcessInfo.processInfo.environment["FUSION_GALAXY261_CAPTURES"], DisposableTestRoot.isCapturePath(root, prefix: "fusion-galaxy261-") {
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: root).appendingPathComponent("\(name)-3d-scene.png"))
            let whole = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: whole)
            try XCTUnwrap(whole.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: root).appendingPathComponent("\(name)-hosted-window.png"))
            try JSONSerialization.data(withJSONObject: metrics, options: [.sortedKeys, .prettyPrinted]).write(to: URL(fileURLWithPath: root).appendingPathComponent("\(name)-metrics.json"))
            if name == "real-vault" {
                let camera = try XCTUnwrap(view.pointOfView).simdTransform
                for mode in NativeMemoryGalaxyStore.ColorMode.allCases {
                    store.colorMode = mode
                    try await galaxy261Until { view.colorMode == mode }
                    SCNTransaction.flush()
                    let sameCamera = try XCTUnwrap(view.pointOfView).simdTransform
                    XCTAssertEqual(sameCamera.columns.0, camera.columns.0)
                    XCTAssertEqual(sameCamera.columns.1, camera.columns.1)
                    XCTAssertEqual(sameCamera.columns.2, camera.columns.2)
                    XCTAssertEqual(sameCamera.columns.3, camera.columns.3)
                    let image = try XCTUnwrap(view.snapshot().tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                    try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to:
                        URL(fileURLWithPath: root).appendingPathComponent("real-vault-\(mode.rawValue.lowercased())-3d-scene.png"))
                }
            }
        }
        return metrics
    }
}

@MainActor private final class Galaxy261HostedLoader: NativeMemoryGalaxyLoading {
    var result: MemoryGalaxyResultV2
    init(_ result: MemoryGalaxyResultV2) { self.result = result }
    func load(selectionGeneration: UInt64) async throws -> MemoryGalaxyResultV2 { result }
    func cancel() async {}
}
@MainActor private func galaxy261Until(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
    let end = ContinuousClock.now.advanced(by: timeout)
    while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
    if !condition() { XCTFail("Hosted Galaxy did not reach the expected state"); throw NativeMemoryGalaxyError.deadline }
}
private func galaxy261Seconds(_ time: Duration) -> Double { Double(time.components.seconds) + Double(time.components.attoseconds) / 1e18 }

private enum Galaxy322FrameCapture {
    struct Measurement {
        let samples: Int
        let intervals: Int
        let coveredSeconds: Double
        let coverage: Double
        let frameIntervalsMilliseconds: [Double]
        let meanMilliseconds: Double
        let p95Milliseconds: Double
        var meanFPS: Double { 1_000 / meanMilliseconds }
    }

    static func measure(_ samples: [TimeInterval], windowSeconds: Double) -> Measurement? {
        guard samples.count >= 2, windowSeconds > 0 else { return nil }
        let intervals = zip(samples, samples.dropFirst()).map { ($1 - $0) * 1_000 }
        guard intervals.allSatisfy({ $0 > 0 }), let first = samples.first, let last = samples.last else { return nil }
        let sorted = intervals.sorted()
        let covered = last - first
        return Measurement(samples: samples.count, intervals: intervals.count, coveredSeconds: covered,
            coverage: covered / windowSeconds, frameIntervalsMilliseconds: intervals,
            meanMilliseconds: intervals.reduce(0, +) / Double(intervals.count),
            p95Milliseconds: sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1])
    }
}
@MainActor private func galaxy261Descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(galaxy261Descendants) }
private func galaxy261Fixture(notes count: Int) throws -> MemoryGalaxyResultV2 {
    let folders: [MemoryGalaxyResultV2.Node] = (0..<min(4, count)).map { index in
        .init(id: "folder:G\(index)", kind: .folder, scope: .vault, label: "G\(index)", path: "G\(index)",
            parentId: nil, workspaceKey: nil, size: nil, updatedAt: nil, referenceCount: 0, parseState: nil)
    }
    let nodes = (0..<count).map { index in
        MemoryGalaxyResultV2.Node(id: "note:G\(index % 4)/N\(index).md", kind: .note, scope: .vault, label: "N\(index)", path: "G\(index % 4)/N\(index).md",
            parentId: "folder:G\(index % 4)", workspaceKey: nil, size: 0, updatedAt: 0, referenceCount: count > 1 ? 2 : 0, parseState: .parsed)
    }
    let edges: [MemoryGalaxyResultV2.Edge] = count > 1 ? (0..<count).map { index in
        let target = (index + 1) % count
        return .init(id: "reference:\(nodes[index].id):\(nodes[target].id)", source: nodes[index].id, target: nodes[target].id, kind: .reference)
    } : []
    let hierarchy: [MemoryGalaxyResultV2.Edge] = nodes.map { node in
        .init(id: "hierarchy:\(node.parentId!):\(node.id)", source: node.parentId!, target: node.id, kind: .hierarchy)
    }
    let result = MemoryGalaxyResultV2(version: 2, snapshotId: UUID().uuidString.lowercased(), generatedAt: 0,
        status: .complete, parse: .init(eligibleDocuments: count, parsedDocuments: count, parsedUTF8Bytes: 0, readUTF8Bytes: 0,
            omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0)), inventoryComplete: true,
        noteCount: count, folderCount: folders.count, nodes: folders + nodes, edges: hierarchy + edges, layout: .markdown)
    try result.validate(); return result
}
