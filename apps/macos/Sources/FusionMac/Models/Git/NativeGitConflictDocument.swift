import Foundation

/// Line-exact conflict choices for an editor draft. Saving still uses the
/// editor's guarded write path; this value never reads or writes a repository.
struct NativeGitConflictDocument {
    enum Choice { case ours, theirs, both }
    struct Region {
        let lines: Range<Int>
        let ours: Range<Int>
        let theirs: Range<Int>
    }

    let regions: [Region]
    private let lines: [String]

    init?(_ text: String) {
        let lines = text.components(separatedBy: "\n")
        var regions: [Region] = []
        var index = 0
        while index < lines.count {
            guard Self.marker(lines[index]) == .start else {
                if Self.marker(lines[index]) != nil { return nil }
                index += 1
                continue
            }
            let start = index
            index += 1
            let ours = index
            while index < lines.count && Self.marker(lines[index]) == nil { index += 1 }
            let oursEnd = index
            if index < lines.count, Self.marker(lines[index]) == .base {
                index += 1
                while index < lines.count && Self.marker(lines[index]) == nil { index += 1 }
            }
            guard index < lines.count, Self.marker(lines[index]) == .divider else { return nil }
            index += 1
            let theirs = index
            while index < lines.count && Self.marker(lines[index]) == nil { index += 1 }
            guard index < lines.count, Self.marker(lines[index]) == .end else { return nil }
            regions.append(Region(lines: start..<(index + 1), ours: ours..<oursEnd, theirs: theirs..<index))
            index += 1
        }
        guard !regions.isEmpty else { return nil }
        self.lines = lines; self.regions = regions
    }

    static func hasMarkers(_ text: String) -> Bool {
        text.components(separatedBy: "\n").contains { line in
            guard let kind = marker(line) else { return false }
            return kind != .base
        }
    }

    func accept(_ choice: Choice, region index: Int) -> String? {
        guard regions.indices.contains(index) else { return nil }
        let region = regions[index]
        let chosen: [String]
        switch choice {
        case .ours: chosen = Array(lines[region.ours])
        case .theirs: chosen = Array(lines[region.theirs])
        case .both: chosen = Array(lines[region.ours]) + Array(lines[region.theirs])
        }
        return (Array(lines[..<region.lines.lowerBound]) + chosen + Array(lines[region.lines.upperBound...])).joined(separator: "\n")
    }

    private enum Marker { case start, base, divider, end }
    private static func marker(_ line: String) -> Marker? {
        let text = line.hasSuffix("\r") ? String(line.dropLast()) : line
        if text.hasPrefix("<<<<<<<") { return .start }
        if text.hasPrefix("|||||||") { return .base }
        if text.hasPrefix("=======") { return .divider }
        if text.hasPrefix(">>>>>>>") { return .end }
        return nil
    }
}
