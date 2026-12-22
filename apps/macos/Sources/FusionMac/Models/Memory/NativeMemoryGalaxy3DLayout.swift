import Foundation
import simd

/// Session-only coordinates. Input order and wall-clock timing never influence the result.
struct NativeMemoryGalaxy3DLayout: Sendable {
    enum ForceSpacing: String, CaseIterable, Sendable {
        case compact = "Compact"
        case balanced = "Balanced"
        case spread = "Spread"

        var linkDistance: Float {
            switch self {
            case .compact: 18
            case .balanced: 30
            case .spread: 48
            }
        }
    }

    let spacing: ForceSpacing
    let positions: [Data: SIMD3<Float>]
    let degrees: [Data: Int]
    let orderedIDs: [Data]
    let referencePairs: [(Int, Int)]
    let communities: NativeMemoryGalaxy3DCommunities
    let tick: Int

    init(spacing: ForceSpacing = .balanced, positions: [Data: SIMD3<Float>], degrees: [Data: Int],
         orderedIDs: [Data], referencePairs: [(Int, Int)], communities: NativeMemoryGalaxy3DCommunities, tick: Int) {
        self.spacing = spacing
        self.positions = positions
        self.degrees = degrees
        self.orderedIDs = orderedIDs
        self.referencePairs = referencePairs
        self.communities = communities
        self.tick = tick
    }

    static func compute<S: Sequence, E: Sequence>(nodes: S, edges: E, spacing: ForceSpacing = .balanced,
        progress: @Sendable (Double) -> Void = { _ in },
        includePreviews: Bool = true,
        preview: @Sendable (Self, Double) -> Void = { _, _ in }) throws -> Self
        where S.Element == MemoryGalaxyResultV2.Node, E.Element == MemoryGalaxyResultV2.Edge {
        try Task<Never, Never>.checkCancellation()
        let ordered = nodes.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
        let ids = ordered.map { Data($0.id.utf8) }
        let indices = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        let notes = ordered.indices.filter { ordered[$0].kind == .note }
        var unique = Set<Reference>()
        for edge in edges where edge.kind == .reference {
            try Task<Never, Never>.checkCancellation()
            guard let a = indices[Data(edge.source.utf8)], let b = indices[Data(edge.target.utf8)],
                  a != b, ordered[a].kind == .note, ordered[b].kind == .note else { continue }
            unique.insert(Reference(min(a, b), max(a, b)))
        }
        let references = unique.sorted { $0.a == $1.a ? $0.b < $1.b : $0.a < $1.a }.map { ($0.a, $0.b) }
        var degree = [Int](repeating: 0, count: ids.count)
        for (a, b) in references { degree[a] += 1; degree[b] += 1 }
        let communities = try NativeMemoryGalaxy3DCommunities(ordered: ordered, ids: ids, notes: notes,
            references: references, degrees: degree)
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
        var orphanOffset = 0
        for index in notes {
            if degree[index] == 0 {
                points[index] *= Float(175 + 2 * sqrt(Double(orphanOffset)))
                orphanOffset += 1
            } else {
                points[index] *= 35
            }
        }
        var velocities = [SIMD3<Float>](repeating: .zero, count: ids.count)
        let ticks = notes.isEmpty ? 0 : 300
        let decay = Float(pow(0.001, 1.0 / 300.0))
        var alpha: Float = 1
        progress(ticks == 0 ? 1 : 0)
        if ticks > 0 { for tick in 1...ticks {
            try Task<Never, Never>.checkCancellation()
            let tree = try Octree(points: points, indices: notes)
            var forces = [SIMD3<Float>](repeating: .zero, count: ids.count)
            for index in notes {
                if index & 31 == 0 { try Task<Never, Never>.checkCancellation() }
                forces[index] = try tree.force(on: index, points: points) * alpha
                    - points[index] * (0.002 * alpha)
            }
            for (edgeIndex, pair) in references.enumerated() {
                if edgeIndex & 127 == 0 { try Task<Never, Never>.checkCancellation() }
                let (a, b) = pair
                let delta = points[b] - points[a]
                let distance = max(0.001, simd_length(delta))
                let strength = 1 / Float(min(degree[a], degree[b]))
                let spring = delta * (alpha * strength * (distance - spacing.linkDistance) / distance)
                // Share each correction so high-degree hubs cannot accumulate one full spring per leaf.
                let totalDegree = Float(degree[a] + degree[b])
                forces[a] += spring * (Float(degree[b]) / totalDegree)
                forces[b] -= spring * (Float(degree[a]) / totalDegree)
            }
            for index in notes {
                if index & 31 == 0 { try Task<Never, Never>.checkCancellation() }
                velocities[index] = (velocities[index] + forces[index]) * 0.6
                points[index] += velocities[index]
                guard points[index].x.isFinite, points[index].y.isFinite, points[index].z.isFinite,
                      simd_reduce_max(simd_abs(points[index])) < 100_000 else {
                    throw NativeMemoryGalaxy3DLayoutError.nonFinite
                }
            }
            alpha *= decay
            if tick % 10 == 0 {
                let value = Double(tick) / Double(ticks)
                if includePreviews {
                    let layout = try finish(points: points, ordered: ordered, ids: ids, degree: degree,
                        references: references, communities: communities, spacing: spacing, tick: tick)
                    preview(layout, value)
                }
                progress(value)
            }
        } }
        return try finish(points: points, ordered: ordered, ids: ids, degree: degree,
            references: references, communities: communities, spacing: spacing, tick: ticks)
    }

    private static func finish(points input: [SIMD3<Float>], ordered: [MemoryGalaxyResultV2.Node],
        ids: [Data], degree: [Int], references: [(Int, Int)], communities: NativeMemoryGalaxy3DCommunities,
        spacing: ForceSpacing, tick: Int) throws -> Self {
        var points = input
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
        return .init(spacing: spacing, positions: Dictionary(uniqueKeysWithValues: zip(ids, points)),
            degrees: Dictionary(uniqueKeysWithValues: zip(ids, degree)), orderedIDs: ids,
            referencePairs: references, communities: communities, tick: tick)
    }

    private static func hash(_ id: Data) -> UInt64 {
        id.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    static func threadedForceMatchesStackOracle(_ points: [SIMD3<Float>]) throws -> Bool {
        let tree = try Octree(points: points, indices: Array(points.indices))
        for index in points.indices {
            if try tree.force(on: index, points: points) != tree.forceWithStack(on: index, points: points) { return false }
        }
        return true
    }
    #endif
}

private struct Reference: Hashable {
    let a: Int
    let b: Int
    init(_ a: Int, _ b: Int) { self.a = a; self.b = b }
}

enum NativeMemoryGalaxy3DLayoutError: Error { case nonFinite }

struct NativeMemoryGalaxy3DCommunities: Sendable {
    struct Group: Sendable {
        let id: Data
        let memberIDs: [Data]
        let name: String
        var count: Int { memberIDs.count }
    }
    let membership: [Data: Data]
    let groups: [Group]
    let colorRank: [Data: Int]

    init(ordered: [MemoryGalaxyResultV2.Node], ids: [Data], notes: [Int],
         references: [(Int, Int)], degrees: [Int]) throws {
        var neighbors = [[Int]](repeating: [], count: ids.count)
        for (offset, pair) in references.enumerated() {
            if offset & 127 == 0 { try Task<Never, Never>.checkCancellation() }
            neighbors[pair.0].append(pair.1); neighbors[pair.1].append(pair.0)
        }
        for index in notes { neighbors[index].sort() }
        var labels = Array(ids.indices)
        for _ in 0..<50 {
            try Task<Never, Never>.checkCancellation()
            var changed = false
            for index in notes where !neighbors[index].isEmpty {
                if index & 31 == 0 { try Task<Never, Never>.checkCancellation() }
                var votes = [Int: Int]()
                for (offset, neighbor) in neighbors[index].enumerated() {
                    if offset & 127 == 0 { try Task<Never, Never>.checkCancellation() }
                    votes[labels[neighbor], default: 0] += 1
                }
                var best = labels[index], bestVotes = -1
                for (label, count) in votes where count > bestVotes || (count == bestVotes && label < best) {
                    best = label; bestVotes = count
                }
                if best != labels[index] { labels[index] = best; changed = true }
            }
            if !changed { break }
        }
        var members = [Int: [Int]]()
        for index in notes where degrees[index] > 0 { members[labels[index], default: []].append(index) }
        let unsorted = members.values.map { indices -> Group in
            let sorted = indices.sorted()
            let leader = sorted.sorted { degrees[$0] == degrees[$1] ? $0 < $1 : degrees[$0] > degrees[$1] }.first!
            return Group(id: ids[sorted[0]], memberIDs: sorted.map { ids[$0] }, name: ordered[leader].label)
        }
        groups = unsorted.sorted { $0.count == $1.count ? $0.id.lexicographicallyPrecedes($1.id) : $0.count > $1.count }
        membership = Dictionary(uniqueKeysWithValues: members.values.flatMap { indices -> [(Data, Data)] in
            let stableID = ids[indices.min()!]
            return indices.map { (ids[$0], stableID) }
        })
        colorRank = Dictionary(uniqueKeysWithValues: groups.prefix(12).enumerated().map { ($1.id, $0) })
    }
}

/// The view accepts only work from its latest snapshot, including after Forget or replacement.
struct NativeMemoryGalaxy3DLayoutGeneration {
    private(set) var identity: String?
    private(set) var layout: NativeMemoryGalaxy3DLayout?

    mutating func begin(_ identity: String?) {
        self.identity = identity
        layout = nil
    }

    mutating func cancel() { begin(nil) }

    @discardableResult mutating func publish(_ layout: NativeMemoryGalaxy3DLayout, for identity: String) -> Bool {
        guard self.identity == identity else { return false }
        self.layout = layout
        return true
    }
}

private struct Octree {
    private struct Cell {
        var center: SIMD3<Float>
        var half: Float
        var mass = 0
        var sum = SIMD3<Float>.zero
        var point: Int? = nil
        var firstChild = -1
        var nextAfter = -1
        var isLeaf: Bool { firstChild == -1 }
    }
    private var cells: [Cell]

    init(points: [SIMD3<Float>], indices: [Int]) throws {
        let maximum = indices.reduce(Float(1)) { max($0, simd_reduce_max(simd_abs(points[$1]))) }
        cells = [Cell(center: .zero, half: maximum + 1)]
        cells.reserveCapacity(max(1, indices.count * 2))
        for (offset, index) in indices.enumerated() {
            if offset & 31 == 0 { try Task<Never, Never>.checkCancellation() }
            insert(index, at: 0, points: points)
        }
        for index in cells.indices where cells[index].mass > 0 {
            cells[index].sum /= Float(cells[index].mass)
        }
        var pending = [(0, -1)]
        while let (index, successor) = pending.popLast() {
            cells[index].nextAfter = successor
            let first = cells[index].firstChild
            if first >= 0 {
                for octant in 0..<8 {
                    pending.append((first + octant, octant == 0 ? successor : first + octant - 1))
                }
            }
        }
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
        cells[index].firstChild = start
    }

    private mutating func insertChild(_ point: Int, at cellIndex: Int, points: [SIMD3<Float>]) {
        let center = cells[cellIndex].center
        let position = points[point]
        let octant = (position.x >= center.x ? 1 : 0) | (position.y >= center.y ? 2 : 0) | (position.z >= center.z ? 4 : 0)
        insert(point, at: cells[cellIndex].firstChild + octant, points: points)
    }

    func force(on index: Int, points: [SIMD3<Float>]) throws -> SIMD3<Float> {
        guard !cells.isEmpty else { return .zero }
        var result = SIMD3<Float>.zero
        let position = points[index]
        var cellIndex = 0
        var visits = 0
        while cellIndex >= 0 {
            visits += 1
            if visits & 127 == 0 { try Task<Never, Never>.checkCancellation() }
            let cell = cells[cellIndex]
            if cell.mass == 0 || (cell.isLeaf && cell.point == index && cell.mass == 1) {
                cellIndex = cell.nextAfter
                continue
            }
            let delta = position - cell.sum
            let distanceSquared = simd_length_squared(delta) + 16
            let containsTarget = simd_reduce_max(simd_abs(position - cell.center)) <= cell.half
            if cell.isLeaf || (!containsTarget && cell.half * 2 / sqrt(distanceSquared) < 1.2) {
                result += delta * (1.5 * Float(cell.mass) / distanceSquared)
                cellIndex = cell.nextAfter
            } else {
                cellIndex = cell.firstChild + 7
            }
        }
        return result
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    func forceWithStack(on index: Int, points: [SIMD3<Float>]) throws -> SIMD3<Float> {
        var result = SIMD3<Float>.zero
        var stack = [0]
        while let cellIndex = stack.popLast() {
            let cell = cells[cellIndex]
            guard cell.mass > 0 else { continue }
            if cell.isLeaf && cell.point == index && cell.mass == 1 { continue }
            let delta = points[index] - cell.sum
            let distanceSquared = simd_length_squared(delta) + 16
            let containsTarget = simd_reduce_max(simd_abs(points[index] - cell.center)) <= cell.half
            if cell.isLeaf || (!containsTarget && cell.half * 2 / sqrt(distanceSquared) < 1.2) {
                result += delta * (1.5 * Float(cell.mass) / distanceSquared)
            } else {
                for octant in 0..<8 { stack.append(cell.firstChild + octant) }
            }
        }
        return result
    }
    #endif
}
