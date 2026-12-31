import Foundation
import FusionCore
import SwiftUI

/// A chat-local action backed by a durable native checkpoint, independent of provider output.
struct ChatDeletionUndoView: View {
    @Environment(NativeProjectServices.self) private var services
    let workspace: WorkspaceStore
    let chat: NativeChatPaneStore
    let paneID: UUID
    let threadID: UUID
    let generation: UInt64
    let selection: ProjectSelectionContext
    let record: NativeChatToolRecord

    @State private var deletion: WorkspaceStore.ChatDeletion?
    @State private var busy = false
    @State private var restored = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            if let deletion {
                HStack {
                    Label(deletion.path.checkpointDisplayPath, systemImage: restored ? "checkmark.circle" : "trash")
                        .lineLimit(1).truncationMode(.middle)
                    if restored {
                        Text("Restored")
                    } else {
                        Button(deletion.isVerified ? "Undo" : "Restore Saved Copy") {
                            busy = true
                            Task { await restore(deletion) }
                        }
                        .disabled(busy || chat.isRunning || workspace.isInputFrozen || workspace.hasPendingConfirmation)
                        .help("Restore the saved item if the original path is still empty.")
                        .accessibilityIdentifier("chat.undoDeletion")
                    }
                }
                if let issue {
                    Text(issue).foregroundStyle(Spectrum.warning)
                }
            }
        }
        .font(.caption)
        .task(id: selection) {
            deletion = nil
            issue = nil
            restored = false
            let saved = try? await workspace.chatDeletion(for: record, chat: chat, paneID: paneID,
                threadID: threadID, generation: generation, selection: selection)
            if !Task.isCancelled { deletion = saved }
        }
    }

    private func restore(_ saved: WorkspaceStore.ChatDeletion) async {
        defer { busy = false }
        issue = nil
        do {
            try await workspace.undoChatDeletion(saved, record: record, chat: chat, paneID: paneID,
                threadID: threadID, generation: generation, selection: selection, services: services)
            if deletion == saved { restored = true }
        } catch NativeProjectCheckpointFiles.Failure.changed {
            issue = "The original path is occupied or changed. No item was replaced."
        } catch ProjectAccessError.writeUpgradeRequired {
            issue = "Allow editing for this project to restore the item."
        } catch NativeAgentEditorMutationError.openCommandFiles {
            issue = "Close open source files before restoring the folder."
        } catch NativeAgentEditorMutationError.openFile {
            issue = "Save or close the open file before restoring it."
        } catch NativeProjectCheckpointFiles.Failure.publicationUnknown {
            issue = "Check the original path. Fusion could not verify the restore."
        } catch {
            issue = "Restore unavailable. Check the project and its saved checkpoints."
        }
    }
}
