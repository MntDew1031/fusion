import CoreGraphics
import Foundation

/// Fixed galaxy-2d-v1 coordinates. Visibility never changes this input.
struct NativeMemoryGalaxyLayout: Sendable {
    struct Position: Hashable, Sendable {
        let x: Double
        let y: Double
    }

    let positions: [Data: Position]
    let bounds: (minX: Double, minY: Double, maxX: Double, maxY: Double)

    init<S: Sequence>(_ nodes: S) where S.Element == MemoryGalaxyResultV2.Node {
        let nodes = Array(nodes)
        var groups = [Data: [MemoryGalaxyResultV2.Node]]()
        for node in nodes {
            let group: String
            if node.scope == .vault { group = node.path.contains("/") || node.kind != .note ? String(node.path.split(separator: "/").first ?? "") : "" }
            else if node.path == "workspaces" { group = "workspaces" }
            else if node.scope == .workspace { group = "workspaces/\(node.workspaceKey ?? "")" }
            else { group = node.scope.rawValue }
            groups[Data(group.utf8), default: []].append(node)
        }
        let keys = groups.keys.sorted { left, right in
            func rank(_ key: String) -> Int {
                switch key {
                case "shared": 0
                case "workspaces": 1
                case "handoffs": 3
                default: 2
                }
            }
            let l = String(decoding: left, as: UTF8.self), r = String(decoding: right, as: UTF8.self)
            return rank(l) == rank(r) ? left.lexicographicallyPrecedes(right) : rank(l) < rank(r)
        }
        let maxRadius = groups.values.map { 36 * sqrt(Double(max(0, $0.count - 1))) }.max() ?? 0
        let stride = 2 * maxRadius + 120
        var result = [Data: Position]()
        for (groupIndex, groupKey) in keys.enumerated() {
            let key = String(decoding: groupKey, as: UTF8.self)
            let members = (groups[groupKey] ?? []).sorted { left, right in
                let leftRoot = left.path == key, rightRoot = right.path == key
                if leftRoot != rightRoot { return leftRoot }
                let kinds: [MemoryGalaxyResultV2.Kind] = [.scope, .workspace, .folder, .note]
                let lk = kinds.firstIndex(of: left.kind)!, rk = kinds.firstIndex(of: right.kind)!
                return lk == rk ? Self.lessUTF8(left.path, right.path) : lk < rk
            }
            let cx = Double(groupIndex % 3) * stride, cy = Double(groupIndex / 3) * stride
            let phase = Double(Self.fnv1a32(key) % 628) / 100
            var spiralIndex = 0
            for node in members {
                if node.path == key {
                    result[Data(node.id.utf8)] = Position(x: cx, y: cy)
                } else {
                    let i = Double(spiralIndex)
                    let radius = 36 * sqrt(i + 1)
                    let angle = i * .pi * (3 - sqrt(5)) + phase
                    result[Data(node.id.utf8)] = Position(x: cx + radius * cos(angle), y: cy + radius * sin(angle))
                    spiralIndex += 1
                }
            }
        }
        positions = result
        let xs = result.values.map(\.x), ys = result.values.map(\.y)
        bounds = (xs.min() ?? 0, ys.min() ?? 0, xs.max() ?? 0, ys.max() ?? 0)
    }

    static func lessUTF8(_ left: String, _ right: String) -> Bool {
        left.utf8.lexicographicallyPrecedes(right.utf8)
    }

    static func fnv1a32(_ value: String) -> UInt32 {
        value.utf8.reduce(2_166_136_261) { ($0 ^ UInt32($1)) &* 16_777_619 }
    }
}

struct NativeMemoryGalaxyCamera: Equatable {
    var zoom = 1.0
    var offsetX = 0.0
    var offsetY = 0.0

    mutating func setZoom(_ value: Double) {
        guard value.isFinite else { return }
        zoom = min(4, max(0.02, value))
    }

    func nodeRadius(isNote: Bool) -> CGFloat {
        // Scale dense overview dots with the graph; keep them visible at minimum zoom.
        CGFloat(max(isNote ? 0.6 : 0.9, (isNote ? 6 : 9) * min(1, zoom)))
    }

    func screen(_ point: NativeMemoryGalaxyLayout.Position, size: CGSize) -> CGPoint {
        CGPoint(x: size.width / 2 + point.x * zoom + offsetX,
                y: size.height / 2 + point.y * zoom + offsetY)
    }

    func world(_ point: CGPoint, size: CGSize) -> NativeMemoryGalaxyLayout.Position {
        .init(x: (point.x - size.width / 2 - offsetX) / zoom,
              y: (point.y - size.height / 2 - offsetY) / zoom)
    }

    mutating func fit(_ layout: NativeMemoryGalaxyLayout, size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        let width = max(1, layout.bounds.maxX - layout.bounds.minX + 96)
        let height = max(1, layout.bounds.maxY - layout.bounds.minY + 96)
        setZoom(min(Double(size.width) / width, Double(size.height) / height))
        offsetX = -(layout.bounds.minX + layout.bounds.maxX) * zoom / 2
        offsetY = -(layout.bounds.minY + layout.bounds.maxY) * zoom / 2
    }
}
