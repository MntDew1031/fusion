import Darwin
import Foundation
import FusionCore

/// Bounded project-local Git-style patterns. Excluded parent directories are
/// never enqueued, so a later negation cannot resurrect a child through them.
struct ProjectSearchIgnoreRule: Sendable {
    static let maximumRules = 256
    private let directory: ProjectRelativePath
    private let components: [String]
    private let anchored: Bool
    private let directoriesOnly: Bool
    let negated: Bool

    static func parse(_ text: String, directory: ProjectRelativePath) throws -> [Self] {
        var rules: [Self] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            var pattern = raw
            while pattern.last == " " {
                let escapes = pattern.dropLast().reversed().prefix(while: { $0 == "\\" }).count
                if escapes % 2 != 0 { break }
                pattern = pattern.dropLast()
            }
            guard !pattern.isEmpty, pattern.first != "#" else { continue }
            let negate = pattern.first == "!"
            if negate { pattern = pattern.dropFirst() }
            let directoriesOnly = pattern.last == "/"
            if directoriesOnly { pattern = pattern.dropLast() }
            let anchored = pattern.contains("/")
            if pattern.first == "/" { pattern = pattern.dropFirst() }
            if pattern.isEmpty { continue }
            guard pattern.utf8.count <= 512, rules.count < maximumRules else { throw ProjectError.workBudgetExceeded }
            let components = pattern.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !components.contains(""), !components.contains(where: { $0.contains("\0") }),
                  components.count <= ProjectLimits.maximumPathDepth else { throw ProjectError.invalidName }
            rules.append(Self(directory: directory, components: components, anchored: anchored,
                              directoriesOnly: directoriesOnly, negated: negate))
        }
        return rules
    }

    func matches(_ entry: ProjectEntry) -> Bool {
        if directoriesOnly && entry.kind != .directory { return false }
        let path = entry.id.relativePath.components
        guard path.count > directory.components.count, path.starts(with: directory.components) else { return false }
        if !anchored { return Self.matches(components[0], path.last!) }
        let relative = Array(path.dropFirst(directory.components.count))
        var previous = [Bool](repeating: false, count: relative.count + 1)
        previous[0] = true
        for (index, component) in components.enumerated() {
            var current = [Bool](repeating: false, count: previous.count)
            if component == "**" {
                let trailing = index == components.count - 1 && index > 0
                current[0] = !trailing && previous[0]
                for n in 1...relative.count {
                    current[n] = current[n - 1] || previous[n - 1] || (!trailing && previous[n])
                }
            } else {
                for n in 1...relative.count {
                    current[n] = previous[n - 1] && Self.matches(component, relative[n - 1])
                }
            }
            previous = current
        }
        return previous[relative.count]
    }

    private static func matches(_ pattern: String, _ name: ProjectRawName) -> Bool {
        let bytes = name.bytes.map { CChar(bitPattern: $0) } + [0]
        return bytes.withUnsafeBufferPointer { fnmatch(pattern, $0.baseAddress!, 0) == 0 }
    }
}
