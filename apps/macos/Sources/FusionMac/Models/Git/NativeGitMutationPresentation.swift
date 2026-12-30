import Foundation

/// Display-only projection of an index mutation. The normalized initializer
/// keeps UI tests independent of private publication and blob receipt values.
struct NativeGitMutationPresentation: Equatable, Sendable {
    enum IndexKind: Equatable, Sendable { case notCommitted, committed, publicationUnknown }
    enum Tone: Equatable, Sendable { case working, success, warning, failure }

    struct Action: Equatable, Sendable {
        let title: String
        let systemImage: String
        let help: String

        init?(group: NativeGitChangesPresentation.Group) {
            switch group {
            case .staged:
                title = "Unstage File"
                systemImage = "minus.circle"
                help = "Restore this path’s index state from HEAD. The working file and unsaved edits stay unchanged."
            case .unstaged, .untracked:
                title = "Stage File"
                systemImage = "plus.circle"
                help = "Stage the saved file on disk. Unsaved edits stay in the editor."
            case .conflicts:
                title = "Mark Resolved"
                systemImage = "checkmark.circle"
                help = "Stage the saved conflict resolution on disk. Unsaved editor changes and remaining conflict markers block this action."
            case .recoveryMetadata: return nil
            }
        }
    }

    let title: String
    let detail: String
    let systemImage: String
    let tone: Tone

    private init(title: String, detail: String, systemImage: String, tone: Tone) {
        self.title = title; self.detail = detail; self.systemImage = systemImage; self.tone = tone
    }

    init?(isMutating: Bool, outcome: NativeGitIndexMutationOperation.Outcome?) {
        if let count = outcome?.stageAllCompletedCount {
            self.init(title: count == 1 ? "File staged" : "Files staged",
                detail: "Staged saved changes for \(count) \(count == 1 ? "file" : "files").",
                systemImage: "checkmark.circle", tone: .success)
            return
        }
        if let stop = outcome?.commitAllStop {
            let reason: String
            switch stop.reason {
            case .accessChanged: reason = "project access changed"
            case .readUnavailable: reason = "Git status could not be read after staging"
            case .repositoryChanged: reason = "the repository changed during staging"
            case .headChanged: reason = "the branch or HEAD changed"
            case .indexChanged: reason = "the Git index changed after staging"
            case .recoverySetChanged: reason = "the set of protected recovery files changed"
            case .conflictsAppeared: reason = "a merge conflict appeared"
            case .fileSetChanged: reason = "the changed-file set no longer matched this batch"
            case .stageFailed: reason = "a staging step failed"
            case .stagePublicationUnknown: reason = "the latest staging result could not be confirmed"
            case .cleanupIncomplete: reason = "Git cleanup did not finish"
            case .cancelled: reason = "the action was cancelled"
            }
            if stop.stagesOnly {
                let explanation = stop.reason == .stageFailed && outcome?.failure == .differentRecoveryVolume
                    ? Self.failureCopy(.differentRecoveryVolume, action: .stage).detail
                    : "Staging stopped because \(reason). Refresh to check the current changes."
                self.init(title: "Stage all stopped",
                    detail: "\(stop.stagedCount) of \(stop.totalCount) files staged. \(explanation)",
                    systemImage: "exclamationmark.triangle", tone: .warning)
            } else {
                self.init(title: "Commit all stopped",
                    detail: "\(stop.stagedCount) of \(stop.totalCount) files staged by Fusion before stopping. Commit all stopped because \(reason). No commit was attempted by Fusion. Refresh and inspect the repository before continuing.",
                    systemImage: "exclamationmark.triangle", tone: .warning)
            }
            return
        }
        if let outcome, outcome.intent.action == .commit || outcome.intent.action == .discard || outcome.intent.action == .resolve ||
            outcome.intent.branch != nil || outcome.intent.worktree != nil
            || outcome.intent.hunk != nil && outcome.failure == nil {
            let success: String?
            switch outcome.intent.action {
            case .commit:
                success = outcome.commitHash.map { "Committed \(String($0.prefix(7)))" }
            case .discard:
                success = outcome.discarded ? "Unstaged changes discarded" : nil
            case .resolve:
                success = outcome.index == .notCommitted || outcome.index == .publicationUnknown ? nil : "Conflict marked resolved"
            case .createBranch:
                success = outcome.branchResult.map { "Created branch \($0)" }
            case .switchBranch:
                success = outcome.branchResult.map { "Switched to \($0)" }
            case .createWorktree:
                success = outcome.worktreeResult.map { _ in "Worktree created" }
            case .removeWorktree:
                success = outcome.worktreeResult.map { _ in "Worktree removed" }
            case .stage, .unstage:
                success = outcome.index == .notCommitted || outcome.index == .publicationUnknown ? nil
                    : (outcome.intent.action == .unstage ? "Hunk unstaged" : "Hunk staged")
            }
            if let success {
                let detail = outcome.needsInspection
                    ? outcome.diagnostic ?? "Review the repository before continuing."
                    : (outcome.intent.action == .commit ? "The staged changes were committed."
                       : outcome.intent.action == .resolve ? "The saved file was staged."
                       : (outcome.intent.action == .discard ? "The saved working copy is in Project Checkpoints."
                          : outcome.intent.branch != nil || outcome.intent.worktree != nil
                            ? "Repository view refreshed." : "The working file was preserved."))
                self.init(title: success, detail: detail,
                          systemImage: outcome.needsInspection ? "exclamationmark.triangle" : "checkmark.circle",
                          tone: outcome.needsInspection ? .warning : .success)
            } else if outcome.needsInspection {
                self.init(title: "Git action needs inspection",
                          detail: outcome.diagnostic ?? "Inspect the repository before trying again.",
                          systemImage: "exclamationmark.triangle", tone: .warning)
            } else {
                let copy = Self.failureCopy(outcome.failure, action: outcome.intent.action)
                let title = if outcome.diagnostic == nil { copy.title }
                    else if outcome.intent.action == .commit { "Commit failed" }
                    else if outcome.intent.branch != nil { "Branch action refused" }
                    else if outcome.intent.worktree != nil { "Worktree action refused" }
                    else { copy.title }
                self.init(title: title,
                          detail: outcome.diagnostic ?? copy.detail, systemImage: copy.systemImage, tone: copy.tone)
            }
            return
        }

        guard let outcome else {
            self.init(isMutating: isMutating, action: nil, indexKind: nil, failure: nil,
                      needsInspection: false, isSettled: !isMutating)
            return
        }
        let index: IndexKind
        switch outcome.index {
        case .notCommitted: index = .notCommitted
        case .committed: index = .committed
        case .publicationUnknown: index = .publicationUnknown
        }
        self.init(isMutating: isMutating, action: outcome.intent.action, indexKind: index,
                  failure: outcome.failure, needsInspection: outcome.needsInspection,
                  isSettled: outcome.isSettled, installedBlob: outcome.blob != nil)
    }

    init?(isMutating: Bool, action: NativeGitIndexMutationIntent.Action?, indexKind index: IndexKind?,
          failure: NativeGitIndexMutationOperation.Failure?, needsInspection: Bool,
          isSettled: Bool, installedBlob: Bool = false) {
        if isMutating && index == nil {
            title = "Updating Git index…"
            detail = "Stage File uses the saved file on disk. Unsaved edits stay in the editor."
            systemImage = "arrow.triangle.2.circlepath"
            tone = .working
            return
        }
        guard let index else { return nil }

        switch index {
        case .committed:
            let verb = Self.pastTense(action)
            if !isSettled {
                title = "File \(verb); review needed"
                detail = "The Git index changed, but cleanup is incomplete. Refresh and inspect the repository before another Git action."
                systemImage = "exclamationmark.triangle"
                tone = .warning
            } else if needsInspection {
                title = "File \(verb); review needed"
                detail = "The Git index changed, but the result still needs inspection. Refresh and inspect the repository before another Git action."
                systemImage = "exclamationmark.triangle"
                tone = .warning
            } else {
                title = "File \(verb)"
                detail = Self.isUnstage(action)
                    ? "The file was unstaged. Its working file and unsaved edits were left untouched."
                    : "Fusion staged the saved file on disk. Unsaved edits in the editor were left untouched."
                systemImage = "checkmark.circle"
                tone = .success
            }
        case .publicationUnknown:
            title = "Git index needs inspection"
            var message = "Fusion could not confirm whether the Git index changed. Refresh and inspect the repository before another Git action; Fusion did not roll it back automatically."
            if !isSettled { message += " Cleanup is also incomplete." }
            if installedBlob { message += " A verified Git object may remain in the repository." }
            detail = message
            systemImage = "exclamationmark.triangle"
            tone = .warning
        case .notCommitted:
            let blobDetail = installedBlob
                ? " A verified Git object may remain in the repository; Fusion will not remove it automatically."
                : ""
            if !isSettled || failure == .cleanupIncomplete {
                title = "Git cleanup needs attention"
                detail = "This action did not update the Git index, but cleanup is incomplete. Finish cleanup before trying again." + blobDetail
                systemImage = "exclamationmark.triangle"
                tone = .warning
                return
            }
            if needsInspection || failure == .recoveryRequired {
                title = "Git recovery needs attention"
                detail = "This action did not publish an index update. Refresh and inspect the repository before trying again; Fusion will not roll anything back automatically." + blobDetail
                systemImage = "exclamationmark.triangle"
                tone = .warning
                return
            }
            let result = Self.failureCopy(failure, action: action)
            title = result.title
            detail = result.detail + blobDetail
            systemImage = result.systemImage
            tone = result.tone
        }
    }

    private static func pastTense(_ action: NativeGitIndexMutationIntent.Action?) -> String {
        isUnstage(action) ? "unstaged" : "staged"
    }

    private static func isUnstage(_ action: NativeGitIndexMutationIntent.Action?) -> Bool {
        guard let action else { return false }
        switch action {
        case .stage, .resolve, .commit, .discard, .createBranch, .switchBranch, .createWorktree, .removeWorktree: return false
        case .unstage: return true
        }
    }

    private static func failureCopy(_ failure: NativeGitIndexMutationOperation.Failure?,
                                    action: NativeGitIndexMutationIntent.Action?)
        -> (title: String, detail: String, systemImage: String, tone: Tone) {
        switch failure {
        case .emptyMessage:
            return ("Commit message is required", "Enter a nonempty message.", "text.badge.plus", .failure)
        case .emptyIndex:
            return ("No staged changes", "Stage changes before committing.", "tray", .failure)
        case .hookFailed:
            return ("Commit failed", "Git stopped the commit. Review the hook output.", "exclamationmark.triangle", .failure)
        case .cancelled:
            return (action == .commit ? "Commit cancelled" : action == .discard ? "Discard cancelled"
                    : (isUnstage(action) ? "Unstage cancelled" : "Stage cancelled"),
                    "The Git index was not changed.", "xmark.circle", .warning)
        case .storageFull:
            return ("Git recovery storage limit reached",
                    "Review Fusion’s retained Git recovery records before trying again. The Git index was not changed.",
                    "externaldrive.badge.exclamationmark", .failure)
        case .differentRecoveryVolume:
            return ("Git recovery is on a different volume",
                    "Fusion needs a private recovery folder on the project’s volume. The Git index is unchanged.",
                    "externaldrive.badge.exclamationmark", .failure)
        case .discardRecoveryUnavailable:
            return ("The working copy could not be backed up",
                    "Check storage for Project Checkpoints, then try Discard again.",
                    "externaldrive.badge.exclamationmark", .failure)
        case .unsupportedStorage:
            return ("Git storage is not supported",
                    "Fusion can update the index only on supported local storage. The Git index was not changed.",
                    "externaldrive.badge.xmark", .failure)
        case .busy, .indexLocked:
            return ("Git index is busy",
                    "Another Git operation is using this repository. Refresh, then try again.",
                    "lock", .warning)
        case .staleSelection, .repositoryChanged:
            return ("Changes moved since selection",
                    "Refresh the changes list, then select the file again.",
                    "arrow.clockwise", .warning)
        case .recoveryMetadataProtected:
            return ("Recovery file was not staged",
                    "This file matches a verified Fusion recovery format. Its origin is not known, so Fusion preserves it and excludes it from staging here.",
                    "doc.badge.exclamationmark", .warning)
        case .accessRevoked, .leaseNotOwned:
            return ("Project access changed",
                    "Open the Project again before staging or unstaging files.",
                    "folder.badge.questionmark", .failure)
        case .unsupportedRepository:
            return ("Repository update is not supported",
                    "Fusion cannot stage or unstage this repository configuration yet.",
                    "exclamationmark.triangle", .failure)
        case .unsupportedTool, .unavailable:
            return ("Git tools are unavailable",
                    "Check the installed Apple developer tools, then try again.",
                    "wrench.and.screwdriver", .failure)
        case .tooLarge:
            return ("Git update exceeds the limit",
                    "This file or repository data is too large for the current Git update limit.",
                    "doc.badge.ellipsis", .failure)
        case .timedOut:
            return ("Git update timed out",
                    "The Git index was not changed. Refresh before trying again.",
                    "clock.badge.exclamationmark", .warning)
        case .commandFailed, .malformedResponse, .none:
            return ("Git index was not updated",
                    "Refresh the changes list, then try again.",
                    "exclamationmark.triangle", .failure)
        case .cleanupIncomplete, .recoveryRequired:
            // These are handled before this helper so their required next step
            // remains distinct from an ordinary operation failure.
            return ("Git update needs attention", "Inspect the repository before trying again.",
                    "exclamationmark.triangle", .warning)
        }
    }
}

struct NativeGitDiscardConfirmation {
    let selection: NativeGitSession.MutationSelection
    let displayPath: String

    var message: String {
        "Discard the unstaged changes to “\(displayPath)”? This restores the version in the index. Staged and committed work will stay unchanged."
    }
}
