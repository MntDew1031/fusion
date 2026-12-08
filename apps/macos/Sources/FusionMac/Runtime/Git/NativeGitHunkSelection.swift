import Foundation
import FusionCore

struct NativeGitPreviewMutationBinding: Equatable, Sendable {
    let file: NativeGitSelectedFileObservation.Snapshot?
    let indexSHA256: Data?
}

/// Exact preview and parsed position; neither grants repository access.
struct NativeGitHunkSelection: Equatable, Sendable {
    let preview: NativeGitReadOperation.PreviewReceipt
    let hunk: GitSelectedPatch.Hunk

    init(preview: NativeGitReadOperation.PreviewReceipt, ordinal: Int) throws {
        guard Self.supports(preview.anchor), preview.mutationBinding?.file?.bytes != nil,
              preview.mutationBinding?.indexSHA256 != nil, case .text(let text) = preview.payload else {
            throw NativeGitIndexMutationOperation.Failure.unsupportedRepository
        }
        let patch = try GitSelectedPatch.parse(text.rawBytes, expectedPath: preview.anchor.entry.path.bytes)
        guard patch.hunks.indices.contains(ordinal) else { throw NativeGitIndexMutationOperation.Failure.staleSelection }
        self.preview = preview; hunk = patch.hunks[ordinal]
    }

    static func supports(_ anchor: NativeGitPreviewSelection) -> Bool {
        let entry = anchor.entry
        return entry.kind == .ordinary && anchor.scope != .untracked &&
            (anchor.scope == .staged ? entry.indexStatus == 77 : entry.worktreeStatus == 77) &&
            entry.modes.count == 3 && Set(entry.modes).count == 1 &&
            entry.modes.allSatisfy { $0 == "100644" || $0 == "100755" }
    }
}
