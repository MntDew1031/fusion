import Foundation
import FusionCore

/// Disposable presentation only. Every string is derived from a buffer's own
/// retained display identity, never from the currently selected project. The
/// captured path is already sanitized by its owner and remains presentation
/// metadata only; no value here grants or recovers filesystem authority.
@MainActor
enum EditorSourcePathPresentation {
    enum Origin: Equatable { case draft, source, detached }

    struct Item: Equatable {
        let id: UUID
        let capturedPath: String?
        let relativePath: ProjectRelativePath?
        let displayName: String
    }

    struct Label: Equatable {
        /// Compact tab label, expanded only enough to distinguish open peers.
        let tabText: String
        /// Complete retained location shown in the active-document row.
        let text: String
        /// Untruncated tooltip text naming when the location was captured.
        let detail: String
        /// Untruncated location clause used by accessible controls.
        let accessibility: String
        /// True only when `text` is the captured location from open/create time.
        let isCapturedLocation: Bool
    }

    /// Mirrors the pane's existing admission wording: a source binding without a
    /// live admission is presented as a detached copy, never as a live source.
    static func origin(hasSource: Bool, isAdmittedSource: Bool) -> Origin {
        guard hasSource else { return .draft }
        return isAdmittedSource ? .source : .detached
    }

    static func label(origin: Origin, item: Item, peers: [Item]) -> Label {
        let tabText = disambiguatedTabText(for: item, peers: peers)
        // A draft has no file yet, so it never claims a location even if stale
        // display metadata were accidentally supplied for it.
        guard origin != .draft else {
            return Label(tabText: tabText,
                         text: item.displayName,
                         detail: "New draft. It has no file location until you create it.",
                         accessibility: "no file location",
                         isCapturedLocation: false)
        }

        let detached = origin == .detached
        let closing = detached ? "\nThis editor is no longer bound to that file." : ""
        if let capturedPath = item.capturedPath, !capturedPath.isEmpty {
            return Label(
                tabText: tabText,
                text: capturedPath,
                detail: (detached ? "Detached copy. Origin location" : "Source file. Location")
                    + " captured when this file was opened or created:\n\(capturedPath)" + closing,
                accessibility: detached ? "origin \(capturedPath)" : "at \(capturedPath)",
                isCapturedLocation: true)
        }

        guard let relativePath = item.relativePath, !relativePath.components.isEmpty else {
            return Label(
                tabText: tabText,
                text: item.displayName,
                detail: (detached ? "Detached copy. " : "Source file. ")
                    + "No location was captured when this file was opened or created." + closing,
                accessibility: "no captured location",
                isCapturedLocation: false)
        }
        let relative = displayPath(relativePath)
        return Label(
            tabText: tabText,
            text: relative,
            detail: (detached ? "Detached copy. Project-relative origin path" : "Source file. Project-relative path")
                + "; no absolute location was captured when this file was opened or created:\n\(relative)" + closing,
            accessibility: detached ? "project origin path \(relative)" : "project path \(relative)",
            isCapturedLocation: false)
    }

    private static func disambiguatedTabText(for item: Item, peers: [Item]) -> String {
        let candidates = peers.map { compactCandidate(for: $0, peers: peers) }
        let candidate = compactCandidate(for: item, peers: peers)
        let matchingIndexes = candidates.indices.filter { candidates[$0] == candidate }
        guard matchingIndexes.count > 1 else { return candidate }

        let reserved = Set(candidates)
        var assigned = Set<String>()
        let stableIndexes = matchingIndexes.sorted {
            peers[$0].id.uuidString < peers[$1].id.uuidString
        }
        for index in stableIndexes {
            var ordinal = stableIndexes.firstIndex(of: index).map { $0 + 1 } ?? 1
            var proposed = "\(candidate) (\(ordinal))"
            while reserved.contains(proposed) || assigned.contains(proposed) {
                ordinal += 1
                proposed = "\(candidate) (\(ordinal))"
            }
            assigned.insert(proposed)
            if peers[index].id == item.id { return proposed }
        }
        return candidate
    }

    private static func compactCandidate(for item: Item, peers: [Item]) -> String {
        let collisions = peers.filter { $0.displayName == item.displayName }
        guard collisions.count > 1 else { return item.displayName }

        if let components = relativeComponents(item),
           let unique = shortestUniqueSuffix(components, among: collisions.map {
               relativeComponents($0) ?? [$0.displayName]
           }) {
            return unique
        }

        if let components = capturedComponents(item.capturedPath),
           let unique = shortestUniqueSuffix(components, among: collisions.map {
               capturedComponents($0.capturedPath) ?? [$0.displayName]
           }) {
            return unique
        }

        return item.displayName
    }

    private static func relativeComponents(_ item: Item) -> [String]? {
        guard let path = item.relativePath, !path.components.isEmpty else { return nil }
        return path.components.map(ProjectDisplayPath.component)
    }

    private static func capturedComponents(_ path: String?) -> [String]? {
        guard let path, !path.isEmpty else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return components.isEmpty ? nil : components
    }

    private static func shortestUniqueSuffix(_ components: [String], among paths: [[String]]) -> String? {
        guard !components.isEmpty else { return nil }
        for length in 1...components.count {
            let candidate = Array(components.suffix(length))
            let matching = paths.filter { Array($0.suffix(min(length, $0.count))) == candidate }
            if matching.count == 1 { return candidate.joined(separator: "/") }
        }
        return nil
    }

    private static func displayPath(_ path: ProjectRelativePath) -> String {
        path.components.map(ProjectDisplayPath.component).joined(separator: " › ")
    }
}
