import Foundation
import FusionCore

/// A candidate file entry for Quick Open presentation and disambiguation.
struct QuickOpenFileItem: Identifiable, Hashable, Sendable {
    let entry: ProjectEntry
    let relativePathString: String
    let parentPathString: String
    let fullDisplayPath: String?

    var id: ProjectNodeID { entry.id }
    var displayName: String { entry.displayName }

    init(entry: ProjectEntry, selection: ProjectSelectionContext?) {
        self.entry = entry
        let relPath = entry.id.relativePath
        self.relativePathString = relPath.components.map(ProjectDisplayPath.component).joined(separator: "/")
        if let parent = relPath.parent, !parent.components.isEmpty {
            self.parentPathString = parent.components.map(ProjectDisplayPath.component).joined(separator: "/")
        } else {
            self.parentPathString = ""
        }
        self.fullDisplayPath = selection?.capturedDisplayPath(for: relPath)
    }

    init(entry: ProjectEntry, relativePathString: String, parentPathString: String, fullDisplayPath: String?) {
        self.entry = entry
        self.relativePathString = relativePathString
        self.parentPathString = parentPathString
        self.fullDisplayPath = fullDisplayPath
    }
}
