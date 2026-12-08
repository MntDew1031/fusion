import Foundation
import FusionCore

/// Display-only projection. A row's identity contains its byte-exact Git path
/// and group, so a partially staged file can appear in both relevant groups.
struct NativeGitChangesPresentation: Equatable, Sendable {
    enum Group: String, CaseIterable, Sendable {
        case conflicts = "Conflicts", staged = "Staged", unstaged = "Unstaged", untracked = "Untracked"
        case recoveryMetadata = "Fusion Recovery"
    }
    struct Row: Identifiable, Equatable, Sendable {
        struct ID: Hashable, Sendable { let group: Group; let path: Data }
        let id: ID
        let path: String
        let originalPath: String?
        let status: String
    }
    struct Section: Identifiable, Equatable, Sendable {
        let id: Group
        let rows: [Row]
    }
    let branch: String
    let headDetail: String?
    let sections: [Section]
    let changedFileCount: Int
    let recoveryMetadataCount: Int
    let statusSummary: String

    init(snapshot: GitStatusSnapshot, recognizedRecoveryPaths: Set<Data> = []) {
        branch = snapshot.branch.map(GitStatusPath.escaped) ?? "Detached HEAD"
        switch snapshot.head {
        case .unborn: headDetail = "No commits yet"
        case .commit(let oid): headDetail = snapshot.branch == nil ? String(oid.prefix(7)) : nil
        }
        var groups: [Group: [Row]] = [:]
        var files = Set<Data>()
        var recoveryMetadataCount = 0
        func append(_ entry: GitStatusEntry, _ group: Group, _ status: String) {
            groups[group, default: []].append(Row(id: .init(group: group, path: entry.path.bytes),
                path: entry.path.displayName, originalPath: entry.originalPath?.displayName, status: status))
            if group == .recoveryMetadata { recoveryMetadataCount += 1 }
            else { files.insert(entry.path.bytes) }
        }
        for entry in snapshot.entries {
            switch entry.kind {
            case .ignored: continue
            case .untracked:
                if recognizedRecoveryPaths.contains(entry.path.bytes) {
                    append(entry, .recoveryMetadata, "Preserved")
                } else { append(entry, .untracked, "Untracked") }
            case .unmerged: append(entry, .conflicts, "Conflict")
            case .ordinary, .renamed, .copied:
                if let status = entry.indexStatus, status != 46 {
                    append(entry, .staged, Self.name(status, entry: entry, modeIndex: 0))
                }
                if let status = entry.worktreeStatus, status != 46 {
                    append(entry, .unstaged, Self.name(status, entry: entry, modeIndex: 1))
                }
            }
        }
        let builtSections: [Section] = Group.allCases.compactMap { group in
            guard let rows = groups[group], !rows.isEmpty else { return nil }
            return Section(id: group, rows: rows)
        }
        sections = builtSections
        changedFileCount = files.count
        self.recoveryMetadataCount = recoveryMetadataCount
        if files.isEmpty && recoveryMetadataCount == 0 {
            statusSummary = "Working tree clean"
        } else {
            var parts = ["\(files.count) changed \(files.count == 1 ? "file" : "files")"]
            for section in builtSections {
                let count = section.rows.count
                switch section.id {
                case .conflicts:
                    parts.append("\(count) \(count == 1 ? "conflict" : "conflicts")")
                case .staged:
                    parts.append("\(count) staged")
                case .unstaged:
                    parts.append("\(count) unstaged")
                case .untracked:
                    parts.append("\(count) untracked")
                case .recoveryMetadata:
                    parts.append("\(count) Fusion recovery \(count == 1 ? "file" : "files")")
                }
            }
            statusSummary = parts.joined(separator: " · ")
        }
    }

    private static func name(_ status: UInt8, entry: GitStatusEntry, modeIndex: Int) -> String {
        if status == 77, entry.modes.indices.contains(modeIndex + 1),
           entry.modes[modeIndex] != entry.modes[modeIndex + 1] {
            return "Mode changed"
        }
        return switch status {
        case 65: "Added"
        case 68: "Deleted"
        case 77: "Modified"
        case 82: "Renamed"
        case 67: "Copied"
        case 84: "Type changed"
        default: "Changed"
        }
    }
}
