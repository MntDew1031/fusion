import AppKit
import SwiftUI

struct NativeGitRepositoryDetailsView: View {
    enum Section: String, CaseIterable {
        case changes = "Changes", branches = "Branches", history = "History", worktrees = "Worktrees"
    }

    let section: Section
    let session: NativeGitSession
    let workspace: WorkspaceStore
    let paneID: UUID
    @State private var branchName = ""
    @State private var picker = NativeGitWorktreeFolderPicker()
    @State private var pickerPending = false
    @State private var pickerFailure: String?
    @State private var removal: (NativeGitWorktreeSnapshot.Entry, NativeGitWorktreeDestinationSelection)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if session.repositoryReadFailure != nil {
                Text("Git could not read this view. Refresh the repository and try again.")
                    .padding(12)
            }
            if let pickerFailure { Text(pickerFailure).padding(12) }
            switch section {
            case .changes: EmptyView()
            case .branches: branches
            case .history: history
            case .worktrees: worktrees
            }
        }
        .onChange(of: session.receipt?.operationID, initial: true) { _, id in
            if id != nil { refresh() }
        }
        .onDisappear { picker.cancel() }
        .alert("Remove worktree?", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { entry, picked in
            Button("Cancel", role: .cancel) { removal = nil }
            Button("Remove Worktree", role: .destructive) {
                defer { removal = nil }
                guard session.worktrees?.entries.contains(entry) == true else {
                    pickerFailure = "The worktree list changed. Refresh and try again."
                    return
                }
                mutateWorktree(picked, branch: nil, entry: entry)
            }
        } message: { entry, _ in Text(verbatim: entry.removalMessage) }
    }

    private func refresh() {
        switch section {
        case .changes: break
        case .branches: workspace.readGitRepositoryDetails(paneID: paneID, request: .branches)
        case .history: workspace.readGitRepositoryDetails(paneID: paneID, request: .history(skip: 0))
        case .worktrees: workspace.readGitRepositoryDetails(paneID: paneID, request: .worktrees)
        }
    }

    private var canMutate: Bool {
        workspace.canMutateGitRepository(paneID: paneID) && session.canMutateRepository && !pickerPending
    }

    private var branches: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("New branch name", text: $branchName)
                    .accessibilityIdentifier("fusion.git.branch.name")
                Button("Create Branch") {
                    workspace.mutateGitBranch(paneID: paneID, action: .create, name: branchName)
                }
                .disabled(!canMutate || !NativeGitCommitOperation.validBranch(branchName))
            }
            if let list = session.branches {
                List(list) { branch in
                    HStack {
                        Text(verbatim: branch.displayName)
                        Spacer()
                        if branch.isCurrent { Text("Current").foregroundStyle(.secondary) }
                        else if branch.isRemoteTracking { Text("Remote tracking").foregroundStyle(.secondary) }
                        else {
                            Button("Switch") {
                                let name = String(decoding: branch.ref.dropFirst("refs/heads/".utf8.count), as: UTF8.self)
                                workspace.mutateGitBranch(paneID: paneID, action: .switchTo,
                                    name: name, targetOID: branch.oid)
                            }
                            .disabled(!canMutate || !workspace.gitRepositoryHasClearEditors())
                            .accessibilityLabel("Switch to \(branch.displayName)")
                        }
                    }
                }
            }
        }.padding(12)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let page = session.history {
                HStack {
                    Button("Previous Page") { historyPage(max(0, page.skip - 50)) }
                        .disabled(page.skip == 0 || session.isBusy)
                    Button("Next Page") { historyPage(page.skip + 50) }
                        .disabled(page.commits.count < 50 || page.skip >= 5_000 || session.isBusy)
                }
                if page.commits.isEmpty { Text("No commits on this page.") }
                List(page.commits) { commit in
                    Button {
                        workspace.readGitRepositoryDetails(paneID: paneID, request: .commitFiles(oid: commit.hash))
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: "\(commit.hash.prefix(7))  \(commit.subject)")
                            Text(verbatim: "\(commit.author) · \(commit.relativeDate)")
                                .foregroundStyle(.secondary).font(.caption)
                        }
                    }.buttonStyle(.plain).disabled(session.isBusy)
                }.frame(minHeight: 120)
            }
            if let details = session.commitFiles {
                Text("Changed files · \(details.oid.prefix(7))").font(.headline)
                List(details.files) { file in
                    Button {
                        workspace.readGitRepositoryDetails(paneID: paneID,
                            request: .commitDiff(oid: details.oid, path: file.path))
                    } label: {
                        Text(verbatim: "\(file.status) · \(file.displayPath)")
                    }.buttonStyle(.plain).disabled(session.isBusy)
                }.frame(minHeight: 70, idealHeight: 110, maxHeight: 125)
            }
            if let diff = session.commitDiff {
                switch diff.payload {
                case .text(let text):
                    NativeGitPreviewText(text: text, receiptID: diff.operationID, isPatch: true,
                        selectedHunk: nil, onFocus: {})
                        .frame(minHeight: 120)
                case .binary: Text("Binary file. Git provides no text diff.")
                case .metadataOnly: Text("No textual changes.")
                case .nonText: Text("This diff is not valid text.")
                case .tooLarge: Text("The diff exceeds the preview limit.")
                }
            }
        }.padding(12)
    }

    private func historyPage(_ skip: Int) {
        workspace.readGitRepositoryDetails(paneID: paneID, request: .history(skip: skip))
    }

    private var worktrees: some View {
        NativeGitWorktreesView(snapshot: session.worktrees, isBusy: session.isBusy || pickerPending,
            canCreate: canMutate, canOpen: { $0.folderURL != nil && !$0.isBare && $0.prunableReason == nil },
            canRemove: { $0.isRemovalCandidate && canMutate }, onRefresh: refresh,
            onCreate: { worktreeFolder(branch: $0) },
            onOpen: { worktreeFolder(entry: $0, open: true) },
            onRemove: { worktreeFolder(entry: $0) })
    }

    private func worktreeFolder(branch: String? = nil, entry: NativeGitWorktreeSnapshot.Entry? = nil,
                                open: Bool = false) {
        guard !pickerPending, let window = NSApp.keyWindow else { return }
        let sessionID = session.id
        picker.attach(window: window)
        pickerPending = true; pickerFailure = nil
        Task { @MainActor in
            defer { pickerPending = false }
            guard let picked = await picker.chooseFolder(matching: entry, opening: open),
                  workspace.git.sessions[paneID]?.id == sessionID else { return }
            if let entry, entry.folderURL != picked.url {
                pickerFailure = "Choose the exact worktree folder shown in the list."
                return
            }
            if open { workspace.openGitWorktreeFolder(paneID: paneID, picked: picked) }
            else if let entry { removal = (entry, picked) }
            else { mutateWorktree(picked, branch: branch, entry: nil) }
        }
    }

    private func mutateWorktree(_ picked: NativeGitWorktreeDestinationSelection, branch: String?,
                                entry: NativeGitWorktreeSnapshot.Entry?) {
        if !workspace.mutateGitWorktree(paneID: paneID, picked: picked, branch: branch, entry: entry) {
            pickerFailure = "The worktree folder or repository changed. Refresh and try again."
        }
    }
}
