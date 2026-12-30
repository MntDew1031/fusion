import AppKit
import SwiftUI

/// Owns presentation only. The workspace retains every filesystem operation.
struct NativeGitRecoverySheet: View {
    let workspace: WorkspaceStore
    let paneID: UUID
    let onClose: () -> Void
    @State private var confirmation: Confirmation?

    private enum Confirmation {
        case remove(NativeGitIndexRecoverySnapshot, NativeGitIndexRecoverySnapshot.Entry)
        case resume(NativeGitIndexRecoverySnapshot, NativeGitIndexRecoverySnapshot.Cleanup)
        case preparation(NativeGitIndexRecoverySnapshot, NativeGitIndexRecoverySnapshot.Preparation)
        var title: String {
            switch self {
            case .remove: "Remove this recovery backup?"
            case .resume: "Resume this backup cleanup?"
            case .preparation: "Clear this unpublished preparation?"
            }
        }
        var actionTitle: String {
            switch self { case .remove: "Remove Backup"; case .resume: "Resume Cleanup"; case .preparation: "Clear Preparation" }
        }
        var snapshot: NativeGitIndexRecoverySnapshot {
            switch self { case .remove(let snapshot, _), .resume(let snapshot, _), .preparation(let snapshot, _): snapshot }
        }
        var request: NativeGitRecoveryOperation.Request {
            switch self {
            case .remove(let snapshot, let entry): .remove(snapshot, entry)
            case .resume(_, let cleanup): .resume(operationID: cleanup.operationID, manifestSHA256: cleanup.manifestFile.sha256)
            case .preparation(let snapshot, let preparation): .removePreparation(snapshot, preparation)
            }
        }
        var message: String {
            switch self {
            case .preparation: "This removes only the temporary preparation file. Recovery backups, project files and Git history stay unchanged."
            case .remove, .resume: "This permanently removes the saved recovery backup. Your project files, current Git index and Git history are unchanged."
            }
        }
    }

    var body: some View {
        NativeGitRecoveryView(snapshot: workspace.git.recoverySnapshot,
            isWorking: workspace.git.isRecovering, canRunActions: workspace.canUseGitRecovery(paneID: paneID),
            unavailableMessage: unavailableMessage, errorMessage: workspace.git.recoveryMessage,
            refusedActionMessage: refusedActionMessage, canRetryRefusedAction: retryableStage != nil,
            canClose: !workspace.git.isRecovering,
            onRefresh: { _ = workspace.recoverGit(paneID: paneID, request: .inspect) },
            onReadChanges: {
                workspace.refreshVisibleGitChanges(paneID: paneID)
                onClose()
            },
            onRetryRefusedAction: {
                guard let retry = retryableStage else { return }
                guard workspace.mutateGitIndex(paneID: paneID, selection: retry) else { return }
                onClose()
            },
            onCancel: { workspace.git.cancelRecovery() },
            onInspectFolder: {
                guard let snapshot = workspace.git.recoverySnapshot else { return }
                _ = workspace.recoverGit(paneID: paneID, request: .locateFolder(snapshot)) { folder in
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                }
            },
            onReviewRemoval: { snapshot, entry in
                guard workspace.canUseGitRecovery(paneID: paneID) else { return }
                confirmation = .remove(snapshot, entry)
            }, onReviewResume: { snapshot, cleanup in
                guard workspace.canUseGitRecovery(paneID: paneID) else { return }
                confirmation = .resume(snapshot, cleanup)
            }, onReviewPreparation: { snapshot, preparation in
                guard workspace.canUseGitRecovery(paneID: paneID) else { return }
                confirmation = .preparation(snapshot, preparation)
            }, onClose: onClose)
        .interactiveDismissDisabled(workspace.git.isRecovering)
        .alert(confirmation?.title ?? "Review backup cleanup", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), presenting: confirmation) { selected in
                Button(selected.actionTitle, role: .destructive) {
                    guard workspace.git.recoverySnapshot == selected.snapshot else { return }
                    _ = workspace.recoverGit(paneID: paneID, request: selected.request)
                }.disabled(!workspace.canUseGitRecovery(paneID: paneID))
                Button("Cancel", role: .cancel) {}
            } message: { selected in
                Text(verbatim: selected.message)
            }
    }

    private var unavailableMessage: String? {
        guard !workspace.canUseGitRecovery(paneID: paneID), !workspace.git.isRecovering else { return nil }
        if workspace.projects?.selection == nil { return "Open a project to use recovery." }
        return "Finish the current project action or confirmation to use recovery."
    }

    private var refusedActionMessage: String? {
        guard let outcome = workspace.git.sessions[paneID]?.mutationOutcome,
              outcome.index == .notCommitted,
              outcome.needsInspection || outcome.failure != nil else { return nil }
        if let diagnostic = outcome.diagnostic?.trimmingCharacters(in: .whitespacesAndNewlines),
           !diagnostic.isEmpty { return diagnostic }
        return NativeGitMutationPresentation(isMutating: false, outcome: outcome)?.detail ??
            "The Git index was not updated. Read the changes before trying again."
    }

    private var retryableStage: NativeGitSession.MutationSelection? {
        guard let retry = workspace.git.sessions[paneID]?.retryStageSelection(),
              workspace.canMutateGitIndex(paneID: paneID, selection: retry) else { return nil }
        return retry
    }
}
