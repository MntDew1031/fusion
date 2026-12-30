import SwiftUI

struct NativeGitRecoveryListExpansion {
    private var sessionID: UUID?
    private var expanded = false

    mutating func adopt(_ id: UUID?) {
        guard sessionID != id else { return }
        sessionID = id
        expanded = false
    }

    mutating func toggle(_ id: UUID?) {
        adopt(id)
        if id != nil { expanded.toggle() }
    }

    func isOpen(_ id: UUID?) -> Bool { id != nil && sessionID == id && expanded }
}

/// Native status surface. All actions go back to the window owner, which owns
/// admission and cleanup; disappearance of this view never releases a reader.
struct NativeGitChangesView: View {
    @State private var recoveryExpansion = NativeGitRecoveryListExpansion()
    @State private var commitMessage = ""
    @State private var discardConfirmation: NativeGitDiscardConfirmation?
    @State private var section = NativeGitRepositoryDetailsView.Section.changes
    let session: NativeGitSession?
    let canRead: Bool
    let canRecover: Bool
    let canRefresh: Bool
    let canSelectPreview: Bool
    let canOpenCurrentFile: Bool
    let canMutate: (NativeGitSession.MutationSelection?) -> Bool
    let onRead: () -> Void
    var onChooseLinkedPrimary: (() -> Void)? = nil
    let onRefresh: () -> Void
    let onSelectPreview: (NativeGitChangesPresentation.Row.ID) -> Void
    let onOpenCurrentFile: () -> Void
    let onMutate: (NativeGitSession.MutationSelection?) -> Void
    var canStageAll: () -> Bool = { false }
    var onStageAll: () -> Void = {}
    var canCommitAll: (String) -> Bool = { _ in false }
    var onCommitAll: (String) -> Void = { _ in }
    let onFocus: () -> Void
    let onCancel: () -> Void
    let onFinishCleanup: () -> Void
    let onShowRecovery: () -> Void
    var repositoryContext: (workspace: WorkspaceStore, paneID: UUID)?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label("Changes", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.headline)
                Spacer(minLength: 0)
                Button("Recovery…", systemImage: "clock.arrow.circlepath", action: onShowRecovery)
                    .help("Inspect and manage saved Git recovery backups")
                    .disabled(!canRecover)
                if let session, session.isBusy {
                    ProgressView().controlSize(.small)
                    if session.phase != .cleanupIncomplete {
                        Button("Cancel") { onFocus(); onCancel() }
                            .disabled(session.phase == .cancelling || session.phase == .stale)
                    }
                }
                if session?.isCurrent == true {
                    Button("Refresh", systemImage: "arrow.clockwise") { onFocus(); onRefresh() }
                        .labelStyle(.iconOnly).help("Refresh Git changes")
                        .disabled(!canRefresh)
                }
            }
            .padding(.horizontal, 12).frame(height: 36)
            Divider()
            if let repositoryContext,
               let offer = repositoryContext.workspace.agentGitCommitOffer(for: repositoryContext.paneID) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Agent proposed a commit message").font(.callout.weight(.semibold))
                    Text(offer.message).textSelection(.enabled).font(.callout)
                    Button(commitMessage.isEmpty ? "Use proposed message" : "Replace message with proposal") {
                        if let message = repositoryContext.workspace.takeAgentGitCommitOffer(offer) {
                            commitMessage = message
                        }
                    }
                    .disabled(session?.isCurrent != true)
                    .accessibilityIdentifier("fusion.git.agentCommitMessage.use")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                Divider()
            }
            if let session, session.isCurrent, session.receipt != nil, let repositoryContext {
                Picker("Git view", selection: $section) {
                    ForEach(NativeGitRepositoryDetailsView.Section.allCases, id: \.self) {
                        Text($0.rawValue).tag($0)
                    }
                }.pickerStyle(.segmented).disabled(session.isBusy).padding(8)
                Divider()
                if section == .changes {
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    NativeGitRepositoryDetailsView(section: section, session: session,
                        workspace: repositoryContext.workspace, paneID: repositoryContext.paneID)
                        .id(section).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let session,
               let mutation = NativeGitMutationPresentation(isMutating: session.isMutating,
                                                             outcome: session.mutationOutcome) {
                Divider()
                if mutation.tone == .working {
                    mutationBanner(mutation)
                } else {
                    NativeDismissibleNoticeStrip(identity: "gitMutation:\(mutation.title):\(mutation.detail)") {
                        mutationBanner(mutation)
                    }
                }
            }
        }
        .accessibilityIdentifier("fusion.git.changes")
        .onAppear {
            if (session == nil || session?.phase == .stale) && canRead { onRead() }
        }
        .onChange(of: canRead) { _, authorized in
            if authorized && (session == nil || session?.phase == .stale) { onRead() }
        }
        .onChange(of: session?.receipt?.operationID, initial: true) { _, _ in
            guard let session, session.isCurrent, session.previewSelection == nil,
                  canSelectPreview, let rowID = session.suggestedPreviewRowID else { return }
            onSelectPreview(rowID)
        }
        .onChange(of: session?.id) { _, id in
            recoveryExpansion.adopt(id)
            commitMessage = ""
            discardConfirmation = nil
            section = .changes
        }
        .onChange(of: session?.mutationOutcome?.commitHash) { _, hash in
            if hash != nil { commitMessage = "" }
        }
        .alert("Discard unstaged changes?", isPresented: Binding(
            get: { discardConfirmation != nil },
            set: { if !$0 { discardConfirmation = nil } }
        ), presenting: discardConfirmation) { confirmation in
            Button("Cancel", role: .cancel) { discardConfirmation = nil }
            Button("Discard Changes", role: .destructive) {
                onFocus()
                onMutate(confirmation.selection)
                discardConfirmation = nil
            }
        } message: { confirmation in
            Text(verbatim: confirmation.message)
        }
    }

    @ViewBuilder private var content: some View {
        if let session {
            if let changes = session.changes, session.phase != .cleanupIncomplete {
                GeometryReader { geometry in
                    if geometry.size.width >= 640 {
                        HSplitView {
                            status(changes).frame(minWidth: 180, idealWidth: 240, maxWidth: 320)
                            previewView(session).frame(minWidth: 280, maxWidth: .infinity)
                        }
                    } else {
                        VSplitView {
                            status(changes).frame(minHeight: 220, idealHeight: 360)
                            previewView(session).frame(minHeight: 100, maxHeight: .infinity)
                        }
                    }
                }
            } else {
            switch session.phase {
            case .ready:
                if session.isCurrent, let changes = session.changes {
                    status(changes)
                } else { stale }
            case .reading: notice("Reading changes…", "Checking the current project on this Mac.").padding(20)
            case .cancelling: notice("Cancelling…", "Waiting for the Git operation to finish closing.").padding(20)
            case .cleanupIncomplete:
                VStack(alignment: .leading, spacing: 12) {
                    notice("Git cleanup needs attention", session.isMutating ? "The Git operation has not finished closing. Its index outcome is shown below." : "The previous read has not finished closing. Its results have not been applied.")
                    Button("Finish Cleanup") { onFocus(); onFinishCleanup() }
                }.padding(20)
            case .stale: stale
            case .cancelled:
                VStack(alignment: .leading, spacing: 12) {
                    notice("Read cancelled", "Refresh when you’re ready to check for changes.")
                    Button("Refresh") { onFocus(); onRefresh() }.disabled(!canRefresh)
                }.padding(20)
            case .failed:
                VStack(alignment: .leading, spacing: 12) {
                    notice("Changes unavailable", Self.failureMessage(session.failure))
                    if session.failure == .linkedWorktreeGitfile, let onChooseLinkedPrimary {
                        Button("Choose Primary Checkout…") { onFocus(); onChooseLinkedPrimary() }
                            .disabled(!canRead)
                    } else {
                        Button("Try Again") { onFocus(); onRefresh() }.disabled(!canRefresh)
                    }
                }.padding(20)
            case .idle: introduction
            }
            }
        } else { introduction }
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "arrow.triangle.branch").font(.title2).foregroundStyle(Spectrum.secondary)
                .accessibilityHidden(true)
            Text("Source Control").font(.headline)
            Text("Read this project’s Git metadata and files locally to see what changed.")
                .foregroundStyle(Spectrum.secondary)
            if canRead { Button("Try Again", action: onRead).controlSize(.small) }
            if !canRead { Text("Choose a project, or wait for the current operation to finish.").font(.caption).foregroundStyle(Spectrum.secondary) }
            Spacer(minLength: 0)
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var stale: some View {
        VStack(alignment: .leading, spacing: 12) {
            notice("Project access changed", "Read changes again for the current project.")
            Button("Try Again") { onFocus(); onRead() }.disabled(!canRead)
        }.padding(20)
    }

    private func notice(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title).font(.headline)
            Text(verbatim: detail).foregroundStyle(Spectrum.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func status(_ changes: NativeGitChangesPresentation) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch").accessibilityHidden(true)
                Text(verbatim: changes.branch).lineLimit(1).truncationMode(.middle)
                    .help(changes.branch)
                Spacer(minLength: 0)
                if let detail = changes.headDetail {
                    Text(verbatim: detail).foregroundStyle(Spectrum.secondary).font(.caption).lineLimit(1)
                }
                if changes.sections.contains(where: { $0.id == .unstaged || $0.id == .untracked }) {
                    Button("Stage all") { onFocus(); onStageAll() }
                        .controlSize(.small).disabled(!canStageAll())
                        .help("Stage the saved changes listed here")
                        .accessibilityIdentifier("fusion.git.stageAll")
                }
            }.padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            commitArea(changes)
            Divider()
            if changes.recoveryMetadataCount > 0 {
                Button {
                    // The session keeps any selected read-only preview visible when rows collapse.
                    onFocus()
                    recoveryExpansion.toggle(session?.id)
                } label: {
                    Label(recoveryExpansion.isOpen(session?.id)
                          ? "Hide recovery files" : "Fusion Recovery (\(changes.recoveryMetadataCount))",
                          systemImage: recoveryExpansion.isOpen(session?.id) ? "chevron.down" : "chevron.right")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12).frame(height: 34)
                .accessibilityValue(recoveryExpansion.isOpen(session?.id) ? "Expanded" : "Collapsed")
                .accessibilityHint("Inspect preserved recovery-format files. Staging is unavailable here. The selected preview stays open when collapsed.")
                .help("Inspect preserved recovery-format files; staging is unavailable here")
                .accessibilityIdentifier("fusion.git.recovery-summary")
                Divider()
            }
            if changes.sections.isEmpty {
                ContentUnavailableView(changes.statusSummary, systemImage: "checkmark.circle",
                    description: Text("Git reported no staged, unstaged or untracked changes at the last refresh."))
            } else {
                List(selection: previewRowSelection) {
                    ForEach(changes.sections) { section in
                        if section.id != .recoveryMetadata || recoveryExpansion.isOpen(session?.id) {
                            Section {
                                ForEach(section.rows) { row in
                                    let mutationSelection = session?.mutationSelection(rowID: row.id)
                                    let rowCanMutate = canMutate(mutationSelection)
                                    HStack(spacing: 10) {
                                        Image(systemName: section.id == .conflicts ? "exclamationmark.triangle" : "doc")
                                            .foregroundStyle(section.id == .conflicts ? Spectrum.warning : Spectrum.secondary)
                                            .accessibilityHidden(true)
                                        Text(verbatim: row.path).lineLimit(1).truncationMode(.middle)
                                            .help(row.originalPath.map { "\($0) → \(row.path)" } ?? row.path)
                                        Spacer(minLength: 4)
                                        Text(verbatim: row.status).font(.caption).foregroundStyle(Spectrum.secondary)
                                        if (row.id.group == .unstaged || row.id.group == .untracked),
                                           mutationSelection != nil {
                                            Button {
                                                onFocus()
                                                onMutate(mutationSelection)
                                            } label: {
                                                Image(systemName: "plus")
                                            }
                                            .buttonStyle(.borderless)
                                            .controlSize(.small)
                                            .disabled(!rowCanMutate)
                                            .help("Stage \(row.path)")
                                            .accessibilityLabel("Stage \(row.path)")
                                            .accessibilityIdentifier("fusion.git.stage.\(row.id.path.base64EncodedString())")
                                        }
                                    }
                                    .tag(row.id)
                                    .contextMenu {
                                        if mutationSelection != nil, let action = NativeGitMutationPresentation.Action(group: row.id.group) {
                                            Button(action.title, systemImage: action.systemImage) {
                                                onFocus()
                                                onMutate(mutationSelection)
                                            }
                                            .disabled(!rowCanMutate)
                                        }
                                    }
                                    .disabled(!canSelectPreview && !rowCanMutate)
                                    .accessibilityElement(children: .contain)
                                    .accessibilityHint(rowHint(row, canMutate: rowCanMutate))
                                }
                            } header: {
                                Text("\(section.id.rawValue) (\(section.rows.count))")
                            }
                        }
                    }
                }.listStyle(.plain)
                if changes.recoveryMetadataCount > 0 {
                    Text("Files matching a verified Fusion recovery format are preserved and excluded from staging here. Their origin is not known; other untracked files remain available to stage.")
                        .font(.caption).foregroundStyle(Spectrum.secondary).padding(.horizontal, 10)
                }
                if changes.sections.contains(where: { $0.id == .conflicts }) {
                    Text("Open a conflict in Editor, choose a resolution, save, then Mark Resolved.")
                        .font(.caption).foregroundStyle(Spectrum.secondary).padding(.horizontal, 10)
                }
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(changes.statusSummary)
                    Spacer(minLength: 6)
                    refreshTime
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(changes.statusSummary)
                    refreshTime
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption).foregroundStyle(Spectrum.secondary)
            .padding(.horizontal, 10).padding(.vertical, 6)
        }
    }

    @ViewBuilder private var refreshTime: some View {
        if let refreshed = session?.lastStatusRefreshAt {
            Text("Updated \(refreshed.formatted(.dateTime.hour().minute().second()))")
                .accessibilityIdentifier("fusion.git.lastRefresh")
        }
    }

    private func commitArea(_ changes: NativeGitChangesPresentation) -> some View {
        let count = changes.sections.first { $0.id == .staged }?.rows.count ?? 0
        let request = session?.commitMutationSelection(message: commitMessage)
        let allIsAvailable = count == 0 && session?.canCommitAll(message: commitMessage) == true
        let hasConflicts = changes.sections.contains { $0.id == .conflicts }
        let commitHelp = count == 0
            ? "Stage the saved changes and commit them together. Repository hooks can run when you commit."
            : "Commit the staged files. Repository hooks can run when you commit."
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Commit message", text: $commitMessage, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...2)
                    .accessibilityIdentifier("fusion.git.commit.message")
                Button(count == 0 ? "Commit all" : "Commit") {
                    onFocus()
                    if count == 0 { onCommitAll(commitMessage) }
                    else { onMutate(request) }
                }
                .controlSize(.small)
                .disabled(count == 0 ? !allIsAvailable || !canCommitAll(commitMessage) : !canMutate(request))
                .help(commitHelp)
                .accessibilityHint(commitHelp)
                .accessibilityIdentifier("fusion.git.commit")
            }
            if hasConflicts {
                Text("Resolve conflicts before committing.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var previewRowSelection: Binding<NativeGitChangesPresentation.Row.ID?> {
        Binding(get: {
            guard let anchor = session?.previewSelection else { return nil }
            let group: NativeGitChangesPresentation.Group
            switch anchor.scope {
            case .staged: group = .staged
            case .workingTree: group = anchor.entry.kind == .unmerged ? .conflicts : .unstaged
            case .untracked:
                let recoveryID = NativeGitChangesPresentation.Row.ID(group: .recoveryMetadata, path: anchor.entry.path.bytes)
                group = session?.changes?.sections.contains(where: { $0.rows.contains { $0.id == recoveryID } }) == true
                    ? .recoveryMetadata : .untracked
            }
            return .init(group: group, path: anchor.entry.path.bytes)
        }, set: { row in
            guard canSelectPreview, let row else { return }
            onFocus()
            onSelectPreview(row)
        })
    }

    private func previewView(_ session: NativeGitSession) -> some View {
        VStack(spacing: 0) {
            if let row = previewRowSelection.wrappedValue,
               let action = NativeGitMutationPresentation.Action(group: row.group),
               let mutationSelection = session.mutationSelection(rowID: row) {
                HStack(spacing: 12) {
                    Text(action.help).font(.caption).foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(action.title, systemImage: action.systemImage) {
                        onFocus()
                        onMutate(mutationSelection)
                    }
                    .buttonStyle(.fusionProminent)
                    .controlSize(.small)
                    .disabled(!canMutate(mutationSelection))
                    .help(action.help)
                    .accessibilityHint(action.help)
                    if let selection = session.discardMutationSelection(rowID: row),
                       let path = selection.discardPreview?.anchor.entry.path.displayName {
                        Button("Discard…", role: .destructive) {
                            onFocus()
                            discardConfirmation = .init(selection: selection, displayPath: path)
                        }
                        .controlSize(.small)
                        .disabled(!canMutate(selection))
                        .accessibilityIdentifier("fusion.git.discard")
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Spectrum.raised)
                Divider()
            } else if previewRowSelection.wrappedValue?.group == .recoveryMetadata {
                Text("This file matches a verified Fusion recovery format. Its origin is not known, and staging is unavailable here.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                Divider()
            }
            NativeGitPreviewView(session: session, canRetry: canSelectPreview,
                                 canOpenCurrentFile: canOpenCurrentFile, onFocus: onFocus,
                                 onRetry: {
                                     guard canSelectPreview, let row = previewRowSelection.wrappedValue else { return }
                                     onFocus()
                                     onSelectPreview(row)
                                 }, onOpenCurrentFile: onOpenCurrentFile,
                                 canMutateHunk: { receiptID, ordinal in
                                     guard session.preview?.operationID == receiptID, let row = previewRowSelection.wrappedValue else { return false }
                                     return canMutate(session.hunkMutationSelection(rowID: row, ordinal: ordinal))
                                 }, onMutateHunk: { receiptID, ordinal in
                                     guard session.preview?.operationID == receiptID, let row = previewRowSelection.wrappedValue else { return }
                                     onMutate(session.hunkMutationSelection(rowID: row, ordinal: ordinal))
                                 })
        }
    }

    private func mutationBanner(_ presentation: NativeGitMutationPresentation) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if presentation.tone == .working {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Git index update in progress")
            } else {
                Image(systemName: presentation.systemImage)
                    .foregroundStyle(mutationColor(presentation.tone))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: presentation.title).font(.callout.weight(.semibold))
                    .foregroundStyle(mutationColor(presentation.tone))
                Text(verbatim: presentation.detail).font(.caption).foregroundStyle(Spectrum.body)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let retry = session?.retryStageSelection() {
                Button("Try again") { onFocus(); onMutate(retry) }
                    .controlSize(.small).disabled(!canMutate(retry))
                    .accessibilityIdentifier("fusion.git.retryStage")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Spectrum.raised)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fusion.git.mutation-status")
    }

    private func mutationColor(_ tone: NativeGitMutationPresentation.Tone) -> Color {
        switch tone {
        case .working: Spectrum.info
        case .success: Spectrum.success
        case .warning: Spectrum.warning
        case .failure: Spectrum.danger
        }
    }

    private func rowHint(_ row: NativeGitChangesPresentation.Row, canMutate: Bool) -> String {
        if row.id.group == .conflicts {
            return canSelectPreview ? "Preview conflict and open the current file in Editor. Mark Resolved stages only the saved file after all markers are removed." : "Git actions are unavailable while another operation is active"
        }
        if row.id.group == .recoveryMetadata {
            return "Show read-only file preview. This file matches a verified Fusion recovery format and is excluded from staging here."
        }
        guard let action = NativeGitMutationPresentation.Action(group: row.id.group) else {
            return "Show read-only file preview"
        }
        if canSelectPreview && canMutate {
            return "Show read-only file preview. \(action.title) is available from the context menu."
        }
        if canMutate { return "\(action.title) is available from the context menu." }
        if canSelectPreview { return "Show read-only file preview" }
        return "Git actions are unavailable while another operation is active"
    }

    static func failureMessage(_ failure: NativeGitReadOperation.Failure?) -> String {
        switch failure {
        case .notRepository: "This folder is not a Git repository. Open the repository’s root folder and try again."
        case .linkedWorktreeGitfile: "Choose this worktree’s primary checkout to allow Fusion to read shared Git metadata and update it only when you request a Git action. This access lasts for the current project selection."
        case .unsupportedRepository: "This repository uses a configuration that Fusion’s Git reader does not yet support."
        case .repositoryChanged: "The repository changed during the read. Refresh to check it again."
        case .unsupportedTool, .unavailable: "A supported Apple Git toolchain could not be started. Check the installed developer tools and try again."
        case .accessRevoked, .leaseNotOwned: "Project access changed. Open the Project again to read its changes."
        case .tooLarge: "The repository response exceeds the current Git reader limit."
        case .timedOut: "Git did not finish within the read time limit."
        case .cancelled: "The read was cancelled."
        case .ownershipUnknown, .cleanupFailed: "Git has not confirmed that its read finished closing. Try Finish Cleanup."
        case .commandFailed, .malformedResponse, .none: "Git could not return a complete status for this repository."
        }
    }
}
