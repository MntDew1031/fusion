import AppKit
import SwiftUI

struct LocalProjectPaneView: View {
    private struct CheckpointPresentation: Identifiable {
        let selection: ProjectSelectionContext
        var id: UUID { selection.requestID }
    }

    @Environment(\.workspacePaneRole) private var paneRole
    let workspace: WorkspaceStore
    let paneID: UUID
    @SceneStorage private var explorerVisible: Bool
    @SceneStorage private var explorerWidth: Double
    @State private var compactExplorer = false
    @SceneStorage private var savedChangesVisible: Bool
    @State private var changesOverride: Bool?
    private var changesVisible: Bool {
        get { changesOverride ?? savedChangesVisible }
        nonmutating set {
            changesOverride = newValue
            savedChangesVisible = newValue
        }
    }
    @State private var recoveryVisible = false
    @State private var checkpointPresentation: CheckpointPresentation?
    @State private var fileActionPresentation: NativeProjectFileActionsSheet.Presentation?

    init(workspace: WorkspaceStore, paneID: UUID) {
        self.workspace = workspace; self.paneID = paneID
        _explorerVisible = SceneStorage(wrappedValue: true, "fusion.ide.\(paneID).explorer.visible")
        _explorerWidth = SceneStorage(wrappedValue: 0, "fusion.ide.\(paneID).explorer.width")
        _savedChangesVisible = SceneStorage(wrappedValue: false, "fusion.ide.\(paneID).changes.visible")
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = NativeIDELayout(availableWidth: geometry.size.width, preferredExplorerWidth: explorerWidth)
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Button {
                        guard workspace.canChangeCodeCanvas(paneID: paneID) else { return }
                        if changesVisible {
                            changesVisible = false
                            if layout.supportsExplorer { explorerVisible = true }
                            else { compactExplorer = true }
                        } else if layout.supportsExplorer { explorerVisible.toggle() }
                        else { compactExplorer.toggle() }
                        workspace.recordKeyboardFocus(paneID)
                    } label: { Label("Explorer", systemImage: "sidebar.left") }
                        .labelStyle(.iconOnly)
                        .help(changesVisible ? "Show Explorer and Editor" : layout.supportsExplorer && explorerVisible ? "Hide Explorer" : "Show Explorer")
                        .accessibilityValue(!changesVisible && layout.supportsExplorer && explorerVisible ? "Visible" : "Hidden")
                        .disabled(!workspace.canChangeCodeCanvas(paneID: paneID))
                        .popover(isPresented: $compactExplorer, arrowEdge: .top) {
                            ProjectBrowsingPaneView(workspace: workspace, paneID: paneID,
                                onFileAction: presentFileAction)
                                .frame(width: 280, height: 420)
                        }
                    if paneRole == .contextual, let editor = workspace.projects?.editors.pane(paneID: paneID) {
                        NativeEditorTabStrip(workspace: workspace, pane: editor, onSelect: {
                            changesVisible = false
                            compactExplorer = false
                        })
                        .frame(minWidth: 80, maxWidth: .infinity)
                    } else {
                        Spacer(minLength: 0)
                    }
                    Button {
                        guard workspace.canChangeCodeCanvas(paneID: paneID) else { return }
                        changesVisible.toggle()
                        compactExplorer = false
                        workspace.recordKeyboardFocus(paneID)
                    } label: { Label("Changes", systemImage: "arrow.triangle.branch") }
                        .labelStyle(.iconOnly)
                        .help(changesVisible ? "Show Editor" : "Show Git Changes")
                        .accessibilityValue(changesVisible ? "Visible" : "Hidden")
                        .disabled(!workspace.canChangeCodeCanvas(paneID: paneID))
                    Button("Project Checkpoints", systemImage: "clock.arrow.circlepath") {
                        guard let selection = workspace.projects?.selection else { return }
                        checkpointPresentation = CheckpointPresentation(selection: selection)
                    }.labelStyle(.iconOnly)
                        .help("Project Checkpoints and Verification")
                        .disabled(workspace.projects?.selection == nil || !workspace.canChangeCodeCanvas(paneID: paneID))
                    if paneRole == .contextual {
                        if !changesVisible,
                           let editor = workspace.projects?.editors.pane(paneID: paneID),
                           let buffer = editor.selectedBuffer {
                            NativeEditorFileToolbarActions(workspace: workspace, pane: editor, buffer: buffer)
                        }
                        Menu {
                            Button("New File") { workspace.createNewFile(paneID: paneID) }
                                .disabled(!workspace.canCreateNewFile)
                            Divider()
                            Button("Expand Code Workspace") { workspace.requestPreset(.code) }
                                .disabled(!workspace.canRequestLayoutPreset)
                            Button("Show Chat and Code") { workspace.requestPreset(.chatCode) }
                                .disabled(!workspace.canRequestLayoutPreset)
                        } label: { Image(systemName: "ellipsis") }
                            .menuStyle(.borderlessButton).fixedSize()
                            .accessibilityLabel("More Code actions")
                            .help("New File and editor layout")
                    } else {
                        Button("New File", systemImage: "doc.badge.plus") { workspace.createNewFile(paneID: paneID) }
                            .labelStyle(.iconOnly).help("New File (⌥⌘N)")
                            .disabled(!workspace.canCreateNewFile)
                        Menu {
                            Button("Expand Code Workspace") { workspace.requestPreset(.code) }
                            Button("Show Chat and Code") { workspace.requestPreset(.chatCode) }
                        } label: { Label("Editor layout", systemImage: "rectangle.split.2x1") }
                            .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                            .disabled(!workspace.canRequestLayoutPreset)
                    }
                }
                .padding(.horizontal, 10).frame(height: 36)
                Divider()
                Group {
                    // Git has its own file list. Keep the entire work area for
                    // review without overwriting the editor's Explorer preference.
                    if changesVisible {
                        NativeGitChangesView(session: workspace.git.sessions[paneID],
                            canRead: workspace.isPaneVisible(paneID) && workspace.canReadGitChanges(paneID: paneID),
                            canRecover: workspace.canUseGitRecovery(paneID: paneID),
                            canRefresh: workspace.canRefreshGitChanges(paneID: paneID),
                            canSelectPreview: workspace.canSelectGitPreview(paneID: paneID),
                            canOpenCurrentFile: workspace.canOpenSelectedGitPreviewFile(paneID: paneID),
                            canMutate: { workspace.canMutateGitIndex(paneID: paneID, selection: $0) },
                            onRead: {
                                guard changesVisible, workspace.isPaneVisible(paneID) else { return }
                                workspace.readGitChanges(paneID: paneID)
                            },
                            onChooseLinkedPrimary: { workspace.chooseLinkedGitPrimary(paneID: paneID) },
                            onRefresh: { workspace.refreshGitChanges(paneID: paneID) },
                            onSelectPreview: { workspace.selectGitPreview(paneID: paneID, rowID: $0) },
                            onOpenCurrentFile: { workspace.openSelectedGitPreviewFile(paneID: paneID) },
                            onMutate: { _ = workspace.mutateGitIndex(paneID: paneID, selection: $0) },
                            canStageAll: { workspace.canStageAllGitChanges(paneID: paneID) },
                            onStageAll: { _ = workspace.stageAllGitChanges(paneID: paneID) },
                            canCommitAll: { workspace.canCommitAllGitChanges(paneID: paneID, message: $0) },
                            onCommitAll: { _ = workspace.commitAllGitChanges(paneID: paneID, message: $0) },
                            onFocus: {
                                guard changesVisible, workspace.canChangeCodeCanvas(paneID: paneID) else { return }
                                workspace.recordKeyboardFocus(paneID)
                            },
                            onCancel: { workspace.git.cancel(paneID: paneID) },
                            onFinishCleanup: { Task { await workspace.git.finishCleanup(paneID: paneID) } },
                            onShowRecovery: {
                                guard workspace.canChangeCodeCanvas(paneID: paneID) else { return }
                                if workspace.recoverGit(paneID: paneID, request: .inspect) { recoveryVisible = true }
                            }, repositoryContext: (workspace, paneID))
                    } else if layout.supportsExplorer && explorerVisible {
                        NativeExplorerSplitView(
                            workspace: workspace, paneID: paneID,
                            preferredWidth: $explorerWidth, onFileAction: presentFileAction)
                    } else { canvas }
                }
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            }
            .onChange(of: workspace.projects?.filePreview?.hasPendingConsent) { _, pending in
                if pending == true { compactExplorer = false }
            }
            .sheet(item: $checkpointPresentation) { presentation in
                NativeProjectCheckpointSheet(workspace: workspace, selection: presentation.selection)
            }
            .sheet(item: $fileActionPresentation) { presentation in
                NativeProjectFileActionsSheet(workspace: workspace, presentation: presentation)
            }
            .sheet(isPresented: $recoveryVisible) {
                NativeGitRecoverySheet(workspace: workspace, paneID: paneID) { recoveryVisible = false }
            }
            .onChange(of: workspace.projects?.editors.pane(paneID: paneID)?.selectedBufferID) { _, selected in
                // A newly selected buffer (including New File) reveals its editor.
                // Re-selecting the same buffer does not change this observation.
                if selected != nil, workspace.canChangeCodeCanvas(paneID: paneID) {
                    changesVisible = false
                    compactExplorer = false
                }
            }
            .onChange(of: workspace.codeEditorRevealRequest) { _, request in
                guard request?.paneID == paneID, workspace.canRevealCodeEditor(paneID: paneID) else { return }
                changesVisible = false
                compactExplorer = false
            }
            .onChange(of: workspace.gitChangesRevealRequest, initial: true) { _, request in
                guard request?.paneID == paneID, workspace.canChangeCodeCanvas(paneID: paneID) else { return }
                changesVisible = true
                compactExplorer = false
            }
            .onChange(of: workspace.deckProjectRequest, initial: true) { _, request in
                guard let request, request.paneID == paneID, workspace.projects?.selection == request.selection,
                      workspace.canChangeCodeCanvas(paneID: paneID) else { return }
                switch request.action {
                case .newFolder:
                    workspace.consumeDeckProjectRequest(request)
                    presentFileAction(.init(selection: request.selection, action: .create(directory: true)))
                case .searchContents, .searchSymbols:
                    changesVisible = false
                    if layout.supportsExplorer { explorerVisible = true }
                    else { compactExplorer = true }
                }
            }
            .onChange(of: changesVisible, initial: true) { _, visible in
                workspace.setGitChangesVisible(paneID: paneID, visible: visible)
                if visible { workspace.refreshVisibleGitChanges(paneID: paneID) }
            }
            .onChange(of: workspace.isPaneVisible(paneID)) { _, visible in
                guard visible, changesVisible else { return }
                workspace.refreshVisibleGitChanges(paneID: paneID)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
                guard changesVisible, let window = notification.object as? NSWindow else { return }
                workspace.refreshGitChangesForForegroundWindow(paneID: paneID, window: window)
            }
            .onDisappear { workspace.setGitChangesVisible(paneID: paneID, visible: false) }
        }
    }

    private var canvas: some View {
        LocalProjectEditorContent(workspace: workspace, paneID: paneID)
    }

    private func presentFileAction(_ presentation: NativeProjectFileActionsSheet.Presentation) {
        guard workspace.projects?.selection == presentation.selection,
              workspace.projects?.canChooseFolder == true,
              workspace.canChangeCodeCanvas(paneID: paneID) else { return }
        compactExplorer = false
        fileActionPresentation = presentation
    }
}

struct LocalProjectEditorContent: View {
    let workspace: WorkspaceStore
    let paneID: UUID

    @ViewBuilder var body: some View {
        if let pane = workspace.projects?.editors.pane(paneID: paneID) {
            NativeEditorPaneView(workspace: workspace, pane: pane)
        } else {
            ContentUnavailableView("Open a Project", systemImage: "folder", description: Text("Choose a folder to start coding."))
        }
    }
}

struct ProjectBrowsingPaneView: View {
    @Environment(\.workspacePaneRole) private var paneRole: WorkspacePaneRole
    let workspace: WorkspaceStore
    let paneID: UUID
    let onFileAction: (NativeProjectFileActionsSheet.Presentation) -> Void

    var body: some View {
        if let projects = workspace.projects {
            let tree = projects.trees[paneID]
            let matching = projects.selection.map { selected in
                tree?.context?.profileID == selected.profileID &&
                tree?.context?.grantID == selected.grantID &&
                tree?.context?.grantRevision == selected.grantRevision &&
                tree?.context?.rootIdentity == selected.rootIdentity
            } ?? false
            let presentation = LocalProjectPanePresentation.resolve(phase: projects.phase,
                hasSelection: projects.selection != nil, hasMatchingTree: matching,
                isResetting: tree?.isResetting ?? false)
            switch presentation {
            case .tree:
                if let selected = projects.selection, let tree {
                    let contextTarget = workspace.projectChatContextTarget
                    VStack(spacing: 0) {
                        if let notice = LocalProjectPanePresentation.notice(for: projects.phase) {
                            HStack(spacing: 10) {
                                Text(notice).foregroundStyle(Spectrum.secondary)
                                Spacer(minLength: 0)
                                if projects.phase == .opening {
                                    Button("Cancel Opening") { Task { await projects.cancelOpening() } }
                                }
                            }
                            .font(.caption).padding(10)
                            Divider()
                        }
                        ProjectTreeView(tree: tree, title: selected.displayName,
                            rootPath: selected.capturedRootDisplayPath,
                            makeDiscovery: { projects.makeQuickOpenDiscovery(paneID: paneID, purpose: .explorer) },
                            onChooseFolder: { workspace.openProject() },
                            onShowHidden: { visible in await projects.setShowHidden(visible) },
                            onFocus: { workspace.recordKeyboardFocus(paneID) },
                            canReadFile: projects.canRequestFilePreview && !workspace.hasPendingConfirmation,
                            onReadFile: { entry in workspace.openProjectFile(entry, paneID: paneID) },
                            onReadDiscoveredFile: { hit, discovery in
                                guard projects.containsRepositorySearchHit(hit, discovery: discovery) else { return }
                                workspace.openProjectFile(hit.entry, paneID: paneID, discovery: discovery, sourceLine: hit.line)
                            },
                            onAddFileContext: { entry in
                                workspace.addProjectChatContext(entry: entry, paneID: paneID, owner: projects,
                                    tree: tree, selection: selected, target: contextTarget)
                            },
                            onAddSearchContext: { hit, discovery in
                                workspace.addProjectChatContext(entry: hit.entry, hit: hit, discovery: discovery,
                                    paneID: paneID, owner: projects, tree: tree, selection: selected, target: contextTarget)
                            },
                            readActionTitle: "Open in Editor",
                            canRunFileActions: projects.canChooseFolder && workspace.canChangeCodeCanvas(paneID: paneID),
                            onFileAction: { action in
                                onFileAction(.init(selection: selected, action: action))
                            }, deckSearchRequest: deckSearchRequest(selection: selected),
                            onDeckSearchRevealed: workspace.consumeDeckProjectRequest)
                            .id(selected.requestID)
                    }
                }
            case .operation:
                VStack(alignment: .leading, spacing: 14) {
                    Label(LocalProjectPanePresentation.notice(for: projects.phase) ?? "Preparing read-only folder access…", systemImage: "folder")
                        .font(.headline)
                    Text("Your current chats and pane arrangement are kept.")
                        .foregroundStyle(Spectrum.secondary)
                    if projects.phase == .opening {
                        Button("Cancel Opening") { Task { await projects.cancelOpening() } }
                    }
                    Spacer()
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            case .loading:
                ProjectTreeStatusView(phase: .loading, hasRows: false, load: {}, more: {}, retry: {})
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(20)
            case .empty:
                empty
            }
        } else { empty }
    }

    private func deckSearchRequest(selection: ProjectSelectionContext) -> WorkspaceStore.DeckProjectRequest? {
        guard let request = workspace.deckProjectRequest,
              request.action == .searchContents || request.action == .searchSymbols,
              request.paneID == paneID, request.selection == selection else { return nil }
        return request
    }

    private var empty: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Label("Project files", systemImage: "folder")
                    .font(.system(size: 13, weight: .medium))
                Text("Open a Project to browse its files. You choose the folder it works in, and access stays under your control.")
                    .font(.system(size: 12))
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open a Project") { workspace.openProject() }
                    .disabled(workspace.projects?.canChooseFolder != true || workspace.hasPendingConfirmation)
                    .frame(minHeight: 32)
            }
            .frame(maxWidth: 520, alignment: .leading)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(paneRole.background)
        .foregroundStyle(Spectrum.text)
    }
}

/// Keep an already authorized tree useful while a replacement is prepared.
/// Once selection changes, a mismatched/resetting tree must never be displayed.
@MainActor
enum LocalProjectPanePresentation: Equatable {
    case tree, operation, loading, empty

    static func resolve(phase: ProjectWindowStore.Phase, hasSelection: Bool,
                        hasMatchingTree: Bool, isResetting: Bool) -> Self {
        guard phase != .closed else { return .empty }
        if phase == .recoveringProfile || phase == .profileRecoveryFailed { return .operation }
        if hasSelection, hasMatchingTree, !isResetting { return .tree }
        if notice(for: phase) != nil { return .operation }
        return hasSelection ? .loading : .empty
    }

    static func notice(for phase: ProjectWindowStore.Phase) -> String? {
        switch phase {
        case .opening: "Opening Project…"
        case .acknowledging: "Preparing read-only folder access…"
        case .closing: "Cancelling…"
        case .forgetting: "Updating saved access…"
        case .recoveringProfile: "Closing local folders for profile recovery…"
        case .profileRecoveryFailed: "Local folders are paused. Use Retry Reload above to continue."
        case .preparingQuit: "Closing local access before quitting…"
        default: nil
        }
    }

}
