import Foundation
import FusionCore

/// Selection data derived by the session from its current status receipt. It
/// grants no filesystem authority; the operation must claim a fresh native lease
/// and observe the selected entry and HEAD again before and after producing data.
enum NativeGitPreviewScope: Equatable, Sendable { case staged, workingTree, untracked }

struct NativeGitPreviewSelection: Equatable, Sendable {
    let statusOperationID: UUID
    let statusGeneration: UUID
    let sessionID: UUID
    let paneID: UUID
    let project: ProjectSelectionContext
    let entry: GitStatusEntry
    let head: GitStatusSnapshot.Head
    let branch: Data?
    let scope: NativeGitPreviewScope
}

enum NativeGitReadRequest: Equatable, Sendable {
    case status
    case selectedFile(NativeGitPreviewSelection)
    case branches
    case history(skip: Int)
    case commitFiles(oid: String)
    case commitDiff(oid: String, path: Data)
    case worktrees
}
