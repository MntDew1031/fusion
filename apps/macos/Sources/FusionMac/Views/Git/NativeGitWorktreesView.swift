import SwiftUI

/// The window owns picker authority, exact selection and operation settlement.
struct NativeGitWorktreesView: View {
    let snapshot: NativeGitWorktreeSnapshot?
    let isBusy: Bool
    let canCreate: Bool
    let canOpen: (NativeGitWorktreeSnapshot.Entry) -> Bool
    let canRemove: (NativeGitWorktreeSnapshot.Entry) -> Bool
    let onRefresh: () -> Void
    let onCreate: (String) -> Void
    let onOpen: (NativeGitWorktreeSnapshot.Entry) -> Void
    let onRemove: (NativeGitWorktreeSnapshot.Entry) -> Void
    @State private var branch = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Worktrees").font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise", action: onRefresh)
                    .disabled(isBusy)
            }
            HStack {
                TextField("New branch name", text: $branch)
                    .accessibilityIdentifier("fusion.git.worktree.branch")
                Button("Create Worktree…") { onCreate(branch) }
                    .disabled(!canCreate || isBusy || branch.isEmpty)
                    .accessibilityIdentifier("fusion.git.worktree.create")
            }
            Text("Choose an empty destination folder. Each worktree has its own files and branch.")
                .font(.caption).foregroundStyle(.secondary)
            if let snapshot {
                ForEach(snapshot.entries) { entry in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: entry.branchLabel).fontWeight(.medium)
                            Text(verbatim: entry.folderLabel).font(.caption).textSelection(.enabled)
                            if entry.isMain { Text("Main worktree").font(.caption).foregroundStyle(.secondary) }
                            if entry.lockedReason != nil { Text("Locked").font(.caption).foregroundStyle(.secondary) }
                            if entry.prunableReason != nil { Text("Unavailable folder").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button("Open Project") { onOpen(entry) }
                            .disabled(isBusy || !canOpen(entry))
                        if entry.isRemovalCandidate {
                            Button("Remove…", role: .destructive) { onRemove(entry) }
                                .disabled(isBusy || !canRemove(entry))
                        }
                    }.padding(.vertical, 4)
                }
            } else {
                Text(isBusy ? "Reading worktrees…" : "Refresh to list this repository’s worktrees.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .accessibilityIdentifier("fusion.git.worktrees")
    }
}
