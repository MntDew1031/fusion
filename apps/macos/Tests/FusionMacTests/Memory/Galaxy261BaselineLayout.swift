// Test-only frozen 261 solver. Original git blob 0b38b08264da683174429e9ebd70de39e934760b; SHA256 89ee57d0ea7bc14e82a345c086f8501f31a8b079c83a8fe70aba42ab14453432.
// Only type names were mechanically changed; this is never linked into the app target.
import Foundation
import simd
@testable import FusionMac

/// Session-only coordinates. Input order and wall-clock timing never influence the result.
struct Galaxy261BaselineLayout: Sendable {
    let positions: [Data: SIMD3<Float>]
    let degrees: [Data: Int]
    let orderedIDs: [Data]
    let referencePairs: [(Int, Int)]

    static func compute<S: Sequence, E: Sequence>(nodes: S, edges: E,
        progress: @Sendable (Double) -> Void = { _ in }) throws -> Self
        where S.Element == MemoryGalaxyResultV2.Node, E.Element == MemoryGalaxyResultV2.Edge {
        try Task<Never, Never>.checkCancellation()
        let ordered = nodes.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
        let ids = ordered.map { Data($0.id.utf8) }
        let indices = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        let references = edges.filter { $0.kind == .reference }
            .compactMap { edge -> (Int, Int)? in
                guard let a = indices[Data(edge.source.utf8)], let b = indices[Data(edge.target.utf8)], a != b else { return nil }
                return (a, b)
            }
            .sorted { lhs, rhs in lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0 }
        var degree = [Int](repeating: 0, count: ids.count)
        for (a, b) in references { degree[a] += 1; degree[b] += 1 }
        var points = ids.map { id -> SIMD3<Float> in
            var seed = hash(id)
            func unit() -> Float {
                seed &+= 0x9E3779B97F4A7C15
                var x = seed
                x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9
                x = (x ^ (x >> 27)) &* 0x94D049BB133111EB
                x ^= x >> 31
                return Float(x >> 40) / Float(1 << 24)
            }
            let z = 2 * unit() - 1
            let angle = 2 * Float.pi * unit()
            let radius = sqrt(max(0, 1 - z * z))
            return SIMD3<Float>(radius * cos(angle), radius * sin(angle), z)
        }
        let linked = ordered.indices.filter { ordered[$0].kind == .note && degree[$0] > 0 }
        let orphan = ordered.indices.filter { ordered[$0].kind == .note && degree[$0] == 0 }
        for (offset, index) in orphan.enumerated() {
            let radius = Float(175 + 2 * sqrt(Double(offset)))
            points[index] *= radius
        }
        for index in linked { points[index] *= 35 }
        var velocities = [SIMD3<Float>](repeating: .zero, count: ids.count)
        let iterations = linked.isEmpty ? 0 : 40
        progress(iterations == 0 ? 1 : 0)
        for iteration in 0..<iterations {
            try Task<Never, Never>.checkCancellation()
            let tree = Galaxy261BaselineOctree(points: points, indices: linked)
            var forces = [SIMD3<Float>](repeating: .zero, count: ids.count)
            for index in linked {
                if index & 31 == 0 { try Task<Never, Never>.checkCancellation() }
                forces[index] = try tree.force(on: index, points: points) - points[index] * 0.03
            }
            for (edgeIndex, pair) in references.enumerated() {
                if edgeIndex & 127 == 0 { try Task<Never, Never>.checkCancellation() }
                let (a, b) = pair
                guard degree[a] > 0 && degree[b] > 0 else { continue }
                let delta = points[b] - points[a]
                let distance = max(0.001, simd_length(delta))
                let spring = delta * (0.009 * (distance - 20) / distance)
                forces[a] += spring; forces[b] -= spring
            }
            for index in linked {
                velocities[index] = (velocities[index] + forces[index]) * 0.78
                points[index] += velocities[index]
                let radius = simd_length(points[index])
                if radius > 90 { points[index] *= 90 / radius; velocities[index] *= 0.3 }
            }
            if (iteration + 1) % 8 == 0 || iteration + 1 == iterations {
                progress(Double(iteration + 1) / Double(iterations))
            }
        }
        // Accumulate exact byte ancestors once per note; Unicode-normalization aliases stay distinct.
        let folders = Dictionary(uniqueKeysWithValues: ordered.indices.compactMap { index -> (Data, Int)? in
            ordered[index].kind == .note ? nil : (Data(ordered[index].path.utf8), index)
        })
        var sums = [Int: SIMD3<Float>](), counts = [Int: Int]()
        for index in ordered.indices where ordered[index].kind == .note {
            if index & 31 == 0 { try Task<Never, Never>.checkCancellation() }
            let bytes = Array(ordered[index].path.utf8)
            for offset in bytes.indices {
                if offset & 63 == 0 { try Task<Never, Never>.checkCancellation() }
                guard bytes[offset] == 47 else { continue }
                if let folder = folders[Data(bytes[..<offset])] {
                    sums[folder, default: .zero] += points[index]
                    counts[folder, default: 0] += 1
                }
            }
        }
        for index in ordered.indices where ordered[index].kind != .note {
            if index & 31 == 0 { try Task<Never, Never>.checkCancellation() }
            points[index] = counts[index].map { sums[index, default: .zero] / Float($0) } ?? .zero
        }
        return .init(positions: Dictionary(uniqueKeysWithValues: zip(ids, points)),
            degrees: Dictionary(uniqueKeysWithValues: zip(ids, degree)), orderedIDs: ids,
            referencePairs: references)
    }

    private static func hash(_ id: Data) -> UInt64 {
        id.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
    }
}

/// The view accepts only work from its latest snapshot, including after Forget or replacement.
struct Galaxy261BaselineLayoutGeneration {
    private(set) var identity: String?
    private(set) var layout: Galaxy261BaselineLayout?

    mutating func begin(_ identity: String?) {
        self.identity = identity
        layout = nil
    }

    mutating func cancel() { begin(nil) }

    @discardableResult mutating func publish(_ layout: Galaxy261BaselineLayout, for identity: String) -> Bool {
        guard self.identity == identity else { return false }
        self.layout = layout
        return true
    }
}

private struct Galaxy261BaselineOctree {
    private struct Cell {
        var center: SIMD3<Float>
        var half: Float
        var mass = 0
        var sum = SIMD3<Float>.zero
        var point: Int? = nil
        var children = [Int](repeating: -1, count: 8)
        var isLeaf: Bool { children[0] == -1 }
    }
    private var cells: [Cell]

    init(points: [SIMD3<Float>], indices: [Int]) {
        let maximum = indices.reduce(Float(1)) { max($0, simd_reduce_max(simd_abs(points[$1]))) }
        cells = [Cell(center: .zero, half: maximum + 1)]
        cells.reserveCapacity(max(1, indices.count * 2))
        for index in indices { insert(index, at: 0, points: points) }
    }

    private mutating func insert(_ index: Int, at cellIndex: Int, points: [SIMD3<Float>]) {
        cells[cellIndex].mass += 1
        cells[cellIndex].sum += points[index]
        if cells[cellIndex].isLeaf {
            if let existing = cells[cellIndex].point {
                // Coincident points use a softened leaf force; subdivision has a finite floor.
                if cells[cellIndex].half < 0.001 { return }
                cells[cellIndex].point = nil
                subdivide(cellIndex)
                insertChild(existing, at: cellIndex, points: points)
            } else {
                cells[cellIndex].point = index
                return
            }
        }
        insertChild(index, at: cellIndex, points: points)
    }

    private mutating func subdivide(_ index: Int) {
        let cell = cells[index]
        let quarter = cell.half / 2
        let start = cells.count
        for octant in 0..<8 {
            let offset = SIMD3<Float>(octant & 1 == 0 ? -quarter : quarter,
                                      octant & 2 == 0 ? -quarter : quarter,
                                      octant & 4 == 0 ? -quarter : quarter)
            cells.append(Cell(center: cell.center + offset, half: quarter))
        }
        cells[index].children = Array(start..<(start + 8))
    }

    private mutating func insertChild(_ point: Int, at cellIndex: Int, points: [SIMD3<Float>]) {
        let center = cells[cellIndex].center
        let position = points[point]
        let octant = (position.x >= center.x ? 1 : 0) | (position.y >= center.y ? 2 : 0) | (position.z >= center.z ? 4 : 0)
        insert(point, at: cells[cellIndex].children[octant], points: points)
    }

    func force(on index: Int, points: [SIMD3<Float>]) throws -> SIMD3<Float> {
        guard !cells.isEmpty else { return .zero }
        var result = SIMD3<Float>.zero
        var stack = [0]
        var visits = 0
        while let cellIndex = stack.popLast() {
            visits += 1
            if visits & 127 == 0 { try Task<Never, Never>.checkCancellation() }
            let cell = cells[cellIndex]
            guard cell.mass > 0 else { continue }
            if cell.isLeaf && cell.point == index && cell.mass == 1 { continue }
            let delta = points[index] - cell.sum / Float(cell.mass)
            let distanceSquared = simd_length_squared(delta) + 16
            if cell.isLeaf || cell.half * 2 / sqrt(distanceSquared) < 1.2 {
                result += delta * (5 * Float(cell.mass) / (distanceSquared * sqrt(distanceSquared)))
            } else {
                for child in cell.children where child >= 0 { stack.append(child) }
            }
        }
        return result
    }
}
