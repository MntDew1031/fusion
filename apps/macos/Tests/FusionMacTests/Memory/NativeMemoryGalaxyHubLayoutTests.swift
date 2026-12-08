import Foundation
import simd
import XCTest
@testable import FusionMac

final class NativeMemoryGalaxyHubLayoutTests: XCTestCase {
    func test32LeafHubStaysFiniteAtEveryPreviewAndIsByteOrderDeterministic() throws {
        try assertStar(leaves: 32, checkReversedInput: true)
    }

    func test256LeafHubStaysFiniteAtEveryPreviewAndIsByteOrderDeterministic() throws {
        try assertStar(leaves: 256, checkReversedInput: true)
    }

    func testMaximumNoteHubCompletesAllTicksWithFinitePreviews() throws {
        try assertStar(leaves: NativeMemoryGalaxyLimits.maximumNotes - 1, checkReversedInput: false)
    }

    func testHeterogeneousHubsKeepConnectedCommunitiesFiniteAndSeparated() throws {
        let firstCount = 12 + 16
        let secondCount = 16 + 32
        let names = (0..<firstCount).map { "First/N\($0)" }
            + (0..<secondCount).map { "Second/N\($0)" }
        var pairs = [(Int, Int)]()
        for (offset, core, count) in [(0, 12, firstCount), (firstCount, 16, secondCount)] {
            for source in 0..<core {
                for target in (source + 1)..<core { pairs.append((offset + source, offset + target)) }
            }
            for leaf in core..<count { pairs.append((offset, offset + leaf)) }
        }
        pairs.append((11, firstCount + 15))
        let fixture = graph(names: names, pairs: pairs)
        let previews = HubPreviewMeasurements(expectedIDs: Set(fixture.nodes.map { Data($0.id.utf8) }))
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: fixture.nodes, edges: fixture.edges,
            preview: { previews.record($0, progress: $1) })
        assertComplete(layout, nodes: fixture.nodes, edgeCount: pairs.count, previews: previews)
        XCTAssertEqual(layout.degrees[Data(fixture.nodes[0].id.utf8)], 27)
        XCTAssertEqual(layout.degrees[Data(fixture.nodes[firstCount].id.utf8)], 47)
        let groups = try [Array(fixture.nodes[..<firstCount]), Array(fixture.nodes[firstCount...])].map { nodes in
            try nodes.map { try XCTUnwrap(layout.positions[Data($0.id.utf8)]) }
        }
        let centers = groups.map { $0.reduce(SIMD3<Float>.zero, +) / Float($0.count) }
        let separation = simd_distance(centers[0], centers[1])
        let radii = zip(groups, centers).map { points, center in
            sqrt(points.reduce(Float(0)) { $0 + simd_length_squared($1 - center) } / Float(points.count))
        }
        let internalLengths = try pairs.dropLast().map { source, target in
            let a = try XCTUnwrap(layout.positions[Data(fixture.nodes[source].id.utf8)])
            let b = try XCTUnwrap(layout.positions[Data(fixture.nodes[target].id.utf8)])
            return simd_distance(a, b)
        }
        XCTAssertGreaterThan(separation, try XCTUnwrap(radii.max()),
            "Connected hub communities must be farther apart than their RMS internal radius")
        XCTAssertLessThan(internalLengths.reduce(0, +) / Float(internalLengths.count), separation,
            "Internal reference links must be shorter on average than the distance between communities")
    }

    private func assertStar(leaves: Int, checkReversedInput: Bool,
        file: StaticString = #filePath, line: UInt = #line) throws {
        let names = ["Hub"] + (0..<leaves).map { index in
            index == 0 ? "Café" : index == 1 ? "Cafe\u{301}" : "Leaf\(index)"
        }
        let fixture = graph(names: names, pairs: (1...leaves).map { (0, $0) })
        let previews = HubPreviewMeasurements(expectedIDs: Set(fixture.nodes.map { Data($0.id.utf8) }))
        let layout = try NativeMemoryGalaxy3DLayout.compute(nodes: fixture.nodes, edges: fixture.edges,
            preview: { previews.record($0, progress: $1) })
        assertComplete(layout, nodes: fixture.nodes, edgeCount: leaves, previews: previews, file: file, line: line)
        XCTAssertEqual(layout.degrees[Data(fixture.nodes[0].id.utf8)], leaves, file: file, line: line)
        XCTAssertTrue(fixture.nodes.dropFirst().allSatisfy { layout.degrees[Data($0.id.utf8)] == 1 },
            "Every reference must reach its byte-exact leaf ID", file: file, line: line)
        if checkReversedInput {
            let reversed = try NativeMemoryGalaxy3DLayout.compute(nodes: fixture.nodes.reversed(),
                edges: fixture.edges.reversed(), includePreviews: false)
            XCTAssertEqual(reversed.positions, layout.positions, file: file, line: line)
            XCTAssertEqual(reversed.orderedIDs, layout.orderedIDs, file: file, line: line)
            XCTAssertEqual(reversed.tick, 300, file: file, line: line)
        }
    }

    private func assertComplete(_ layout: NativeMemoryGalaxy3DLayout,
        nodes: [MemoryGalaxyResultV2.Node], edgeCount: Int, previews: HubPreviewMeasurements,
        file: StaticString = #filePath, line: UInt = #line) {
        let expectedIDs = Set(nodes.map { Data($0.id.utf8) })
        XCTAssertEqual(expectedIDs.count, nodes.count, file: file, line: line)
        XCTAssertEqual(Set(layout.positions.keys), expectedIDs, file: file, line: line)
        XCTAssertEqual(Set(layout.orderedIDs), expectedIDs, file: file, line: line)
        XCTAssertEqual(layout.referencePairs.count, edgeCount, file: file, line: line)
        XCTAssertEqual(layout.tick, 300, file: file, line: line)
        XCTAssertTrue(layout.positions.values.allSatisfy {
            $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && simd_reduce_max(simd_abs($0)) < 100_000
        }, file: file, line: line)
        let measured = previews.snapshot
        XCTAssertEqual(measured.count, 30, file: file, line: line)
        XCTAssertTrue(measured.ticksInOrder, "Expected each tenth tick through tick 300", file: file, line: line)
        XCTAssertTrue(measured.allIDsMatch, file: file, line: line)
        XCTAssertTrue(measured.allCoordinatesFinite, file: file, line: line)
        XCTAssertLessThan(measured.maximumCoordinate, 100_000, file: file, line: line)
        XCTAssertEqual(measured.lastProgress, 1, file: file, line: line)
    }

    private func graph(names: [String], pairs: [(Int, Int)])
        -> (nodes: [MemoryGalaxyResultV2.Node], edges: [MemoryGalaxyResultV2.Edge]) {
        var degrees = [Int](repeating: 0, count: names.count)
        for (source, target) in pairs { degrees[source] += 1; degrees[target] += 1 }
        let nodes = names.enumerated().map { index, name in
            MemoryGalaxyResultV2.Node(id: "note:\(name).md", kind: .note, scope: .vault,
                label: name, path: "\(name).md", parentId: nil, workspaceKey: nil,
                size: 1, updatedAt: 1, referenceCount: degrees[index], parseState: .parsed)
        }
        let edges = pairs.map { source, target in
            MemoryGalaxyResultV2.Edge(id: "reference:\(nodes[source].id):\(nodes[target].id)",
                source: nodes[source].id, target: nodes[target].id, kind: .reference)
        }
        return (nodes, edges)
    }
}

private final class HubPreviewMeasurements: @unchecked Sendable {
    struct Summary {
        var count = 0
        var ticksInOrder = true
        var allIDsMatch = true
        var allCoordinatesFinite = true
        var maximumCoordinate: Float = 0
        var lastProgress: Double = 0
    }
    private let expectedIDs: Set<Data>
    private let lock = NSLock()
    private var summary = Summary()

    init(expectedIDs: Set<Data>) { self.expectedIDs = expectedIDs }

    func record(_ layout: NativeMemoryGalaxy3DLayout, progress: Double) {
        let idsMatch = Set(layout.positions.keys) == expectedIDs
        let finite = layout.positions.values.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
        let maximum = layout.positions.values.reduce(Float(0)) { max($0, simd_reduce_max(simd_abs($1))) }
        lock.lock(); defer { lock.unlock() }
        summary.count += 1
        summary.ticksInOrder = summary.ticksInOrder && layout.tick == summary.count * 10
        summary.allIDsMatch = summary.allIDsMatch && idsMatch
        summary.allCoordinatesFinite = summary.allCoordinatesFinite && finite
        summary.maximumCoordinate = max(summary.maximumCoordinate, maximum)
        summary.lastProgress = progress
    }

    var snapshot: Summary {
        lock.lock(); defer { lock.unlock() }
        return summary
    }
}
