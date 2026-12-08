import AppKit
import Foundation
import SceneKit
import simd
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGalaxy3DTests: XCTestCase {
    func testLayoutIsByteOrderDeterministicAndKeepsOrphansOutsideLinkedCenter() throws {
        let nodes = fixtureNodes()
        let edges = fixtureEdges()
        let first = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let reversed = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes.reversed(), edges: edges.reversed())
        XCTAssertEqual(first.positions, reversed.positions)
        XCTAssertEqual(first.positions.count, nodes.count)
        let linked = nodes.prefix(3).compactMap { first.positions[Data($0.id.utf8)]?.length }
        let unlinked = nodes.suffix(3).compactMap { first.positions[Data($0.id.utf8)]?.length }
        XCTAssertLessThan(linked.max() ?? .infinity, unlinked.min() ?? 0)
    }

    func testGraphSpacingControlsIncreaseLinkedDistanceWithoutChangingTopology() throws {
        let nodes = fixtureNodes()
        let edges = fixtureEdges()
        let compact = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges, spacing: .compact)
        let balanced = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let spread = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges, spacing: .spread)
        func linkedDistance(_ layout: NativeMemoryGalaxy3DLayout) throws -> Float {
            let linked = try nodes.prefix(3).map { try XCTUnwrap(layout.positions[$0.byteID]) }
            return simd_distance(linked[0], linked[1]) + simd_distance(linked[1], linked[2])
        }
        XCTAssertLessThan(try linkedDistance(compact), try linkedDistance(balanced))
        XCTAssertLessThan(try linkedDistance(balanced), try linkedDistance(spread))
        XCTAssertEqual(spread.degrees, compact.degrees)
        XCTAssertEqual(spread.orderedIDs, compact.orderedIDs)
    }

    func testEmptyAndLongGraphsStayFiniteAndReportCompletion() throws {
        let empty = try NativeMemoryGalaxy3DLayout.compute(nodes: [], edges: [])
        XCTAssertTrue(empty.positions.isEmpty)
        let nodes = (0..<900).map { note("Note\($0)", degree: 2) }
        let edges = ringEdges(count: nodes.count)
        let progress = ProgressSink()
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges) { value in
            progress.append(value)
        }
        XCTAssertEqual(layout.positions.count, nodes.count)
        XCTAssertTrue(layout.positions.values.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
        XCTAssertEqual(progress.last, 1)
    }

    func testCancelledLayoutDoesNotPublish() async throws {
        let nodes = (0..<900).map { note("Note\($0)", degree: 2) }
        let edges = ringEdges(count: nodes.count)
        let task = Task.detached { try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled layout published")
        } catch is CancellationError { }
    }

    func testLargeLinkedLayoutIsFiniteDeterministicAndCancelsInFlight() async throws {
        let count = 3_200
        let nodes = (0..<count).map { note("N\($0)", degree: 2) }
        let edges = (0..<7_400).map { index -> MemoryGalaxyResultV2.Edge in
            let source = index % count
            let target = (source + 1 + (index / count) * 37) % count
            return .init(id: "reference:note:N\(source).md:note:N\(target).md",
                source: "note:N\(source).md", target: "note:N\(target).md", kind: .reference)
        }
        let first = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let reversed = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes.reversed(), edges: edges.reversed())
        XCTAssertEqual(first.positions, reversed.positions)
        XCTAssertEqual(first.positions.count, count)
        XCTAssertTrue(first.positions.values.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })

        let progress = ProgressSink()
        let worker = Task.detached {
            try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges) { progress.append($0) }
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while (progress.last ?? 0) < 0.2 && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(progress.last ?? 0, 0.2)
        worker.cancel()
        do {
            _ = try await worker.value
            XCTFail("In-flight cancellation published a layout")
        } catch is CancellationError { }
    }

    func testReplacedSnapshotRejectsStaleLayoutPublication() throws {
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: fixtureNodes(), edges: fixtureEdges())
        var generation = NativeMemoryGalaxy3DLayoutGeneration()
        generation.begin("first")
        generation.begin("second")
        XCTAssertFalse(generation.publish(layout, for: "first"))
        XCTAssertNil(generation.layout)
        XCTAssertTrue(generation.publish(layout, for: "second"))
        generation.cancel()
        XCTAssertFalse(generation.publish(layout, for: "second"))
        XCTAssertNil(generation.layout)
    }

    func testCanonicalUnicodeAliasesKeepDistinctLabelsFoldersAndPositions() throws {
        let composed = "Café", decomposed = "Cafe\u{301}"
        let nodes: [MemoryGalaxyResultV2.Node] = [
            .init(id: "folder:\(composed)", kind: .folder, scope: .vault, label: composed,
                path: composed, parentId: nil, workspaceKey: nil, size: nil, updatedAt: nil,
                referenceCount: 0, parseState: nil),
            .init(id: "folder:\(decomposed)", kind: .folder, scope: .vault, label: decomposed,
                path: decomposed, parentId: nil, workspaceKey: nil, size: nil, updatedAt: nil,
                referenceCount: 0, parseState: nil),
            .init(id: "note:\(composed)/A.md", kind: .note, scope: .vault, label: "Composed",
                path: "\(composed)/A.md", parentId: "folder:\(composed)", workspaceKey: nil,
                size: 1, updatedAt: 1, referenceCount: 0, parseState: .parsed),
            .init(id: "note:\(decomposed)/B.md", kind: .note, scope: .vault, label: "Decomposed",
                path: "\(decomposed)/B.md", parentId: "folder:\(decomposed)", workspaceKey: nil,
                size: 1, updatedAt: 1, referenceCount: 0, parseState: .parsed),
        ]
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: [MemoryGalaxyResultV2.Edge]())
        let labels = NativeMemoryGalaxy3DGeometry.labels(nodes: nodes)
        XCTAssertEqual(labels.count, 4)
        XCTAssertEqual(labels[Data("note:\(composed)/A.md".utf8)], "Composed")
        XCTAssertEqual(labels[Data("note:\(decomposed)/B.md".utf8)], "Decomposed")
        XCTAssertEqual(layout.positions[Data("folder:\(composed)".utf8)], layout.positions[Data("note:\(composed)/A.md".utf8)])
        XCTAssertEqual(layout.positions[Data("folder:\(decomposed)".utf8)], layout.positions[Data("note:\(decomposed)/B.md".utf8)])
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes, mode: .folder, depth: 1).count, 2)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.folderKey(note("Root", degree: 0)), "(Root)")
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.make(layout: layout, nodes: nodes, edges: [],
            selectedID: "note:\(composed)/A.md", showFolders: true, showHierarchy: false,
            showReferences: true).points.elements.reduce(0) { $0 + $1.primitiveCount }, 4)
    }

    func testOneBatchedPointGeometryFourSizeBinsAndOneLineGeometry() throws {
        let nodes = fixtureNodes()
        let edges = fixtureEdges()
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let geometry = NativeMemoryGalaxy3DGeometry.make(layout: layout, nodes: nodes, edges: edges,
            selectedID: nil, showFolders: false, showHierarchy: false, showReferences: true)
        XCTAssertEqual(geometry.points.elements.count, 4)
        XCTAssertEqual(geometry.points.elements.reduce(0) { $0 + $1.primitiveCount }, nodes.count)
        XCTAssertTrue(geometry.points.elements.allSatisfy { $0.primitiveType == .point })
        XCTAssertEqual(geometry.lines.elements.count, 1)
        XCTAssertEqual(geometry.lines.elements[0].primitiveType, .line)
        XCTAssertEqual(geometry.lines.elements[0].primitiveCount, edges.count)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.degreeBin(0), 0)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.degreeBin(1), 1)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.degreeBin(4), 2)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.degreeBin(12), 3)
        let selected = NativeMemoryGalaxy3DGeometry.make(layout: layout, nodes: nodes, edges: edges,
            selectedID: "note:A.md", showFolders: false, showHierarchy: false, showReferences: true)
        XCTAssertNotEqual(geometry.points.sources(for: .color).first?.data,
                          selected.points.sources(for: .color).first?.data)
    }

    func testTwoDenseCommunitiesSeparateBeyondTheirOwnDiameters() throws {
        let nodes = (0..<24).map { note("Cluster/Note\($0)", degree: 11) }
        let edges: [MemoryGalaxyResultV2.Edge] = (0..<24).flatMap { source in
            ((source + 1)..<24).compactMap { target in
                guard source / 12 == target / 12 || (source == 11 && target == 12) else { return nil }
                return .init(id: "reference:\(nodes[source].id):\(nodes[target].id)",
                    source: nodes[source].id, target: nodes[target].id, kind: .reference)
            }
        }
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let groups = [Array(nodes[..<12]), Array(nodes[12...])].map { group in
            group.compactMap { layout.positions[Data($0.id.utf8)] }
        }
        let centers = groups.map { $0.reduce(SIMD3<Float>.zero, +) / Float($0.count) }
        let diameters = groups.map { group in
            group.enumerated().flatMap { index, point in group.dropFirst(index + 1).map { (point - $0).length } }.max() ?? 0
        }
        XCTAssertGreaterThan((centers[0] - centers[1]).length, diameters.max() ?? 0)
    }

    func testTwelveLinkedCommunitiesReceiveDistinctColorsAndLegendEntries() throws {
        let nodes = (0..<12).flatMap { cluster in
            (0..<3).map { note("Shared/C\(cluster)-N\($0)", degree: 2) }
        }
        let edges: [MemoryGalaxyResultV2.Edge] = (0..<12).flatMap { cluster in
            (0..<3).map { index in
                let source = nodes[cluster * 3 + index], target = nodes[cluster * 3 + (index + 1) % 3]
                return .init(id: "reference:\(source.id):\(target.id)",
                    source: source.id, target: target.id, kind: .reference)
            }
        }
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let geometry = NativeMemoryGalaxy3DGeometry.make(layout: layout, nodes: nodes, edges: edges,
            selectedID: nil, showFolders: false, showHierarchy: false, showReferences: true)
        let colors = try XCTUnwrap(geometry.points.sources(for: .color).first).data
        let distinct = Set((0..<12).map { cluster in
            let index = geometry.renderedIDs.firstIndex(of: "note:Shared/C\(cluster)-N0.md")!
            return Data(colors[(index * 16)..<((index + 1) * 16)])
        })
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes, mode: .cluster, depth: 1).count, 12)
        XCTAssertEqual(distinct.count, 12)
    }

    func testCommunityMembershipIsStableAcrossOrderDuplicatesAndOrphans() throws {
        let nodes = (0..<7).map { note("C\($0)", degree: $0 == 6 ? 0 : 2) }
        let pairs = [(0, 1), (1, 2), (2, 0), (3, 4), (4, 5), (5, 3)]
        let edges = pairs.map { source, target in
            MemoryGalaxyResultV2.Edge(id: "reference:\(nodes[source].id):\(nodes[target].id)",
                source: nodes[source].id, target: nodes[target].id, kind: .reference)
        }
        let duplicates = edges + Array(edges.reversed()) + [.init(id: "self", source: nodes[0].id,
            target: nodes[0].id, kind: .reference)]
        let first = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let reversed = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes.reversed(), edges: duplicates.reversed())
        XCTAssertEqual(first.communities.membership, reversed.communities.membership)
        XCTAssertEqual(first.communities.groups.map(\.id), reversed.communities.groups.map(\.id))
        XCTAssertEqual(first.communities.groups.map(\.count), [3, 3])
        XCTAssertEqual(first.communities.groups.map(\.name), ["C0", "C3"])
        XCTAssertNil(first.communities.membership[Data(nodes[6].id.utf8)])
        XCTAssertEqual(first.referencePairs.count, 6)
        XCTAssertEqual(reversed.referencePairs.count, 6)

        let star = (0..<4).map { note("H\($0)", degree: $0 == 0 ? 3 : 1) }
        let starEdges = (1..<4).map { index in
            MemoryGalaxyResultV2.Edge(id: "reference:\(star[0].id):\(star[index].id)",
                source: star[0].id, target: star[index].id, kind: .reference)
        }
        let starLayout = try NativeMemoryGalaxy3DLayout.compute(nodes: star, edges: starEdges)
        XCTAssertEqual(starLayout.communities.groups.first?.name, "H0")
        XCTAssertEqual(starLayout.communities.groups.first?.count, 4)
    }

    func testOnlyTopTwelveCommunitiesColorAndOrphansStayMuted() throws {
        let nodes = (0..<13).flatMap { cluster in
            (0..<3).map { note("C\(cluster)-N\($0)", degree: 2) }
        } + [note("Orphan", degree: 0)]
        let edges = (0..<13).flatMap { cluster in
            (0..<3).map { index in
                let source = nodes[cluster * 3 + index], target = nodes[cluster * 3 + (index + 1) % 3]
                return MemoryGalaxyResultV2.Edge(id: "reference:\(source.id):\(target.id)",
                    source: source.id, target: target.id, kind: .reference)
            }
        }
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        XCTAssertEqual(layout.communities.groups.count, 13)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes,
            mode: .cluster, depth: 1).count, 12)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legendOverflow(layout: layout, nodes: nodes,
            mode: .cluster, depth: 1), 1)
        let overflow = nodes.first { $0.id == "note:C9-N0.md" }!
        let orphan = nodes.last!
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.color(for: overflow, layout: layout,
            mode: .cluster, depth: 1), NativeMemoryGalaxy3DGeometry.color(for: orphan,
                layout: layout, mode: .cluster, depth: 1))
    }

    func testColorModesAndFolderDepthKeepPositionsAndFullClusterCounts() throws {
        let paths = ["Root/One/Blue/A.md", "Root/One/Red/B.md", "Root/Two/Green/C.md"]
        let nodes = paths.enumerated().map { index, path in
            MemoryGalaxyResultV2.Node(id: "note:\(path)", kind: .note, scope: .vault,
                label: "N\(index)", path: path, parentId: nil, workspaceKey: nil,
                size: 1, updatedAt: 1, referenceCount: 2, parseState: .parsed)
        }
        let edges = [(0, 1), (1, 2), (2, 0)].map { source, target in
            MemoryGalaxyResultV2.Edge(id: "reference:\(nodes[source].id):\(nodes[target].id)",
                source: nodes[source].id, target: nodes[target].id, kind: .reference)
        }
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let cluster = NativeMemoryGalaxy3DGeometry.make(layout: layout, nodes: nodes, edges: edges,
            selectedID: nil, showFolders: false, showHierarchy: false, showReferences: true)
        let plain = NativeMemoryGalaxy3DGeometry.make(layout: layout, nodes: nodes, edges: edges,
            selectedID: nil, showFolders: false, showHierarchy: false, showReferences: true,
            colorMode: .none)
        XCTAssertEqual(cluster.points.sources(for: .vertex).first?.data,
            plain.points.sources(for: .vertex).first?.data)
        XCTAssertNotEqual(cluster.points.sources(for: .color).first?.data,
            plain.points.sources(for: .color).first?.data)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes,
            mode: .cluster, depth: 1).map(\.key), ["N0 (3)"])
        XCTAssertTrue(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes,
            mode: .none, depth: 1).isEmpty)
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes,
            mode: .folder, depth: 1).map(\.key), ["Root"])
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes,
            mode: .folder, depth: 2).map(\.key), ["Root/One", "Root/Two"])
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: nodes,
            mode: .folder, depth: 3).map(\.key), ["Root/One/Blue", "Root/One/Red", "Root/Two/Green"])
        XCTAssertEqual(layout.positions.count, nodes.count)
    }

    func testPreviewMailboxCoalescesAndReducedMotionEmitsOnlyFinalLayout() throws {
        let nodes = fixtureNodes(), edges = fixtureEdges()
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges)
        let mailbox = NativeMemoryGalaxy3DPreviewMailbox()
        XCTAssertTrue(mailbox.offer(layout, progress: 0.1))
        XCTAssertFalse(mailbox.offer(layout, progress: 0.2))
        XCTAssertEqual(mailbox.take()?.progress, 0.2)
        XCTAssertNil(mailbox.take())
        XCTAssertTrue(mailbox.offer(layout, progress: 0.3))
        let previews = ProgressSink(), progress = ProgressSink()
        let settled = try NativeMemoryGalaxy3DLayout.compute(nodes: nodes, edges: edges,
            progress: { progress.append($0) }, includePreviews: false,
            preview: { _, value in previews.append(value) })
        XCTAssertEqual(settled.tick, 300)
        XCTAssertEqual(previews.count, 0)
        XCTAssertEqual(progress.last, 1)
    }

    #if DEBUG
    func testThreadedBarnesHutWalkExactlyMatchesStackWalk() throws {
        let points = (0..<64).map { index in
            SIMD3<Float>(Float(index % 7) * 11 - 30, Float(index % 11) * 7 - 35,
                Float(index % 13) * 5 - 25)
        } + [SIMD3<Float>(0, 0, 0), SIMD3<Float>(0, 0, 0), SIMD3<Float>(700, -900, 150)]
        XCTAssertTrue(try NativeMemoryGalaxy3DLayout.threadedForceMatchesStackOracle(points))
    }
    #endif

    func testCameraOrbitAndFocusMoveTheSingleCamera() {
        let view = NativeMemoryGalaxy3DSceneKitView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let scene = SCNScene()
        let camera = SCNNode()
        camera.camera = SCNCamera()
        scene.rootNode.addChildNode(camera)
        view.scene = scene; view.pointOfView = camera
        view.resetCamera()
        let origin = camera.simdPosition
        view.orbit(deltaX: 100, deltaY: 30)
        XCTAssertNotEqual(camera.simdPosition, origin)
        view.focus(on: SIMD3<Float>(20, 10, -5), animated: false)
        XCTAssertNotEqual(camera.simdPosition, origin)
        XCTAssertEqual(scene.rootNode.childNodes.count, 1)
    }

    func testSearchFocusFollowsPreviewPositionUntilManualCameraInput() throws {
        let view = NativeMemoryGalaxy3DSceneKitView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let scene = SCNScene(), camera = SCNNode()
        camera.camera = SCNCamera(); scene.rootNode.addChildNode(camera)
        view.scene = scene; view.pointOfView = camera; view.resetCamera()
        view.followSearch(Data("A".utf8), position: SIMD3<Float>(10, 0, 0), layoutTick: 10, animated: false)
        let first = camera.simdPosition
        view.followSearch(Data("A".utf8), position: SIMD3<Float>(40, 0, 0), layoutTick: 20, animated: false)
        XCTAssertNotEqual(camera.simdPosition, first)
        view.orbit(deltaX: 20, deltaY: 0)
        let manual = camera.simdPosition
        view.followSearch(Data("A".utf8), position: SIMD3<Float>(80, 0, 0), layoutTick: 30, animated: false)
        XCTAssertEqual(camera.simdPosition, manual)
        view.followSearch(Data("B".utf8), position: SIMD3<Float>(80, 0, 0), layoutTick: 30, animated: false)
        XCTAssertNotEqual(camera.simdPosition, manual)
    }

    func testInitialZeroSizedViewRefitsWhenItsViewportArrives() {
        let view = NativeMemoryGalaxy3DSceneKitView(frame: .zero)
        let scene = SCNScene(), camera = SCNNode()
        camera.camera = SCNCamera(); scene.rootNode.addChildNode(camera)
        view.scene = scene; view.pointOfView = camera; view.sceneRadius = 200
        view.resetCamera(); let initial = camera.simdPosition.z
        view.setFrameSize(.init(width: 800, height: 600))
        XCTAssertLessThan(camera.simdPosition.z, initial / 2)
        XCTAssertGreaterThan(camera.simdPosition.z, 200)
        XCTAssertTrue(camera.simdPosition.z.isFinite)
    }

    func testHoverProjectionMatchesSceneKitThroughCameraAndViewportChanges() throws {
        let view = NativeMemoryGalaxy3DSceneKitView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let scene = SCNScene(), camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.1; camera.camera?.zFar = 5000; camera.camera?.fieldOfView = 55
        scene.rootNode.addChildNode(camera)
        view.scene = scene; view.pointOfView = camera
        view.resetCamera()

        func compare(_ positions: [SIMD3<Float>]) throws {
            SCNTransaction.flush()
            let lens = try XCTUnwrap(camera.camera)
            let worldToClip = simd_float4x4(lens.projectionTransform(withViewportSize: view.bounds.size))
                * camera.presentation.simdWorldTransform.inverse
            for position in positions {
                let reference = view.projectPoint(SCNVector3(position.x, position.y, position.z))
                XCTAssertTrue((0...1).contains(reference.z), "Fixture point must be in front of the camera")
                let actual = try XCTUnwrap(NativeMemoryGalaxy3DSceneKitView.projectedPoint(
                    position, worldToClip: worldToClip, viewport: view.bounds))
                XCTAssertEqual(actual.x, CGFloat(reference.x), accuracy: 0.5)
                XCTAssertEqual(actual.y, CGFloat(reference.y), accuracy: 0.5)
            }
        }

        let aroundOrigin = [SIMD3<Float>(0, 0, 0), SIMD3(40, 30, -25), SIMD3(-55, -15, 20)]
        try compare(aroundOrigin)
        view.orbit(deltaX: 65, deltaY: -22)
        try compare(aroundOrigin)
        let target = SIMD3<Float>(20, 10, -5)
        view.focus(on: target, animated: false)
        try compare([target, target + SIMD3<Float>(25, -15, 10), target + SIMD3<Float>(-35, 20, -10)])
        let pan = SIMD3<Float>(30, -18, 0)
        camera.simdPosition += pan
        camera.simdLook(at: target + pan)
        try compare([target + pan, target + pan + SIMD3<Float>(20, 15, -15)])
        camera.simdPosition += SIMD3<Float>(0, 0, 180)
        try compare([target + pan, target + pan + SIMD3<Float>(20, 15, -15)])
        for size in [NSSize(width: 1200, height: 350), NSSize(width: 350, height: 900)] {
            view.setFrameSize(size)
            try compare([target + pan, target + pan + SIMD3<Float>(20, 15, -15)])
        }
    }

    func testHoverProjectionRejectsInvalidAndBehindCameraPoints() throws {
        let view = NativeMemoryGalaxy3DSceneKitView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let scene = SCNScene(), camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.1; camera.camera?.zFar = 5000; camera.camera?.fieldOfView = 55
        scene.rootNode.addChildNode(camera)
        view.scene = scene; view.pointOfView = camera; view.resetCamera()
        SCNTransaction.flush()
        let lens = try XCTUnwrap(camera.camera)
        let worldToClip = simd_float4x4(lens.projectionTransform(withViewportSize: view.bounds.size))
            * camera.presentation.simdWorldTransform.inverse
        XCTAssertNotNil(NativeMemoryGalaxy3DSceneKitView.projectedPoint(.zero,
            worldToClip: worldToClip, viewport: view.bounds))
        XCTAssertNil(NativeMemoryGalaxy3DSceneKitView.projectedPoint(
            SIMD3<Float>(0, 0, camera.presentation.simdWorldPosition.z + 10),
            worldToClip: worldToClip, viewport: view.bounds))
        XCTAssertNil(NativeMemoryGalaxy3DSceneKitView.projectedPoint(
            SIMD3<Float>(.nan, 0, 0), worldToClip: worldToClip, viewport: view.bounds))
        var invalid = worldToClip
        invalid.columns.3.w = .nan
        XCTAssertNil(NativeMemoryGalaxy3DSceneKitView.projectedPoint(.zero,
            worldToClip: invalid, viewport: view.bounds))
        XCTAssertNil(NativeMemoryGalaxy3DSceneKitView.projectedPoint(.zero,
            worldToClip: worldToClip, viewport: .zero))

        for reverseZ in [false, true] {
            view.usesReverseZ = reverseZ
            SCNTransaction.flush()
            let projection = simd_float4x4(lens.projectionTransform(withViewportSize: view.bounds.size))
                * camera.presentation.simdWorldTransform.inverse
            for (depth, shouldAdmit) in [(Float(0.05), false), (1, true), (4000, true), (6000, false)] {
                let world = camera.presentation.simdWorldTransform * SIMD4<Float>(0, 0, -depth, 1)
                let position = SIMD3<Float>(world.x, world.y, world.z)
                let reference = view.projectPoint(SCNVector3(position.x, position.y, position.z))
                let oracleAdmits = (0...1).contains(reference.z)
                XCTAssertEqual(oracleAdmits, shouldAdmit, "SceneKit depth \(depth), reverseZ \(reverseZ)")
                XCTAssertEqual(NativeMemoryGalaxy3DSceneKitView.projectedPoint(position,
                    worldToClip: projection, viewport: view.bounds) != nil, oracleAdmits,
                    "Hover depth \(depth), reverseZ \(reverseZ)")
            }
        }
    }

    func testHoverNearestKeepsByteIdentityAndTenPointRadius() throws {
        let view = NativeMemoryGalaxy3DSceneKitView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let scene = SCNScene(), camera = SCNNode()
        camera.camera = SCNCamera()
        camera.camera?.zNear = 0.1; camera.camera?.zFar = 5000; camera.camera?.fieldOfView = 55
        scene.rootNode.addChildNode(camera)
        view.scene = scene; view.pointOfView = camera; view.resetCamera()
        let composed = "note:Café.md", decomposed = "note:Cafe\u{301}.md"
        view.hitIDs = [composed, decomposed]
        view.hitLabels = ["Composed", "Decomposed"]
        view.hitPositions = [.zero, .zero]
        SCNTransaction.flush()
        let center = view.projectPoint(SCNVector3Zero)
        let centerPoint = NSPoint(x: CGFloat(center.x), y: CGFloat(center.y))
        XCTAssertEqual(Data(try XCTUnwrap(view.nearest(to: centerPoint)).0.utf8), Data(composed.utf8))
        XCTAssertEqual(view.nearest(to: centerPoint)?.1, "Composed")
        XCTAssertEqual(Data(try XCTUnwrap(view.nearest(to: NSPoint(x: centerPoint.x + 9.5, y: centerPoint.y))).0.utf8),
            Data(composed.utf8))
        XCTAssertNil(view.nearest(to: NSPoint(x: centerPoint.x + 10.5, y: centerPoint.y)))
        view.hitPositions[1] = SIMD3<Float>(60, 0, 0)
        let second = view.projectPoint(SCNVector3(60, 0, 0))
        let hit = try XCTUnwrap(view.nearest(to: NSPoint(x: CGFloat(second.x), y: CGFloat(second.y))))
        XCTAssertEqual(Data(hit.0.utf8), Data(decomposed.utf8))
        XCTAssertEqual(hit.1, "Decomposed")
        view.scene = SCNScene(); view.pointOfView = nil
        XCTAssertNil(view.nearest(to: centerPoint))
    }

    private func fixtureNodes() -> [MemoryGalaxyResultV2.Node] {
        [note("A", degree: 2), note("B", degree: 2), note("C", degree: 2),
         note("D", degree: 0), note("E", degree: 0), note("F", degree: 0)]
    }

    private func fixtureEdges() -> [MemoryGalaxyResultV2.Edge] {
        [("A", "B"), ("B", "C"), ("C", "A")].map { source, target in
            .init(id: "reference:note:\(source).md:note:\(target).md", source: "note:\(source).md",
                  target: "note:\(target).md", kind: .reference)
        }
    }

    private func ringEdges(count: Int) -> [MemoryGalaxyResultV2.Edge] {
        (0..<count).map { index in
            let next = (index + 1) % count
            return .init(id: "reference:note:Note\(index).md:note:Note\(next).md",
                source: "note:Note\(index).md", target: "note:Note\(next).md", kind: .reference)
        }
    }

    private func note(_ name: String, degree: Int) -> MemoryGalaxyResultV2.Node {
        .init(id: "note:\(name).md", kind: .note, scope: .vault, label: name, path: "\(name).md",
              parentId: nil, workspaceKey: nil, size: 1, updatedAt: 1, referenceCount: degree, parseState: .parsed)
    }
}

private extension SIMD3<Float> {
    var length: Float { sqrt(x * x + y * y + z * z) }
}

private final class ProgressSink: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [Double]()
    func append(_ value: Double) { lock.lock(); values.append(value); lock.unlock() }
    var last: Double? { lock.lock(); defer { lock.unlock() }; return values.last }
    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
}
