import SwiftUI

/// Disposable presentation only. Tabs, document text and undo are retained by
/// the owning window/pane stores even while Files or another tab is visible.
struct NativeEditorPaneView: View {
    @Environment(\.workspacePaneRole) private var paneRole
    let workspace: WorkspaceStore
    let pane: EditorPaneStore
    private enum ControlFocus: Hashable { case problems }
    @FocusState private var focusedControl: ControlFocus?
    @State private var showsProblems = false

    var body: some View {
        VStack(spacing: 0) {
            if paneRole == .primary {
                NativeEditorTabStrip(workspace: workspace, pane: pane)
                    .frame(height: 36)
                Divider()
            }
            if let preview = activePreview {
                ProjectEditorPreviewCanvas(workspace: workspace, paneID: pane.paneID, preview: preview)
            } else if let buffer = pane.selectedBuffer {
                let problems = workspace.projects?.languageServices?.problems(for: buffer) ?? NativeEditorProblemsSnapshot(state: .disabled)
                let isDraft = buffer.document.source == nil
                let isSource = pane.isAdmittedSourceEditor(buffer.id)
                let editorTitle = isDraft ? "Draft editor" : isSource ? "Source editor" : "Detached copy editor"
                VStack(spacing: 0) {
                    if paneRole == .primary {
                        HStack(spacing: 8) {
                            let location = Self.pathPresentation(buffer, in: pane)
                            if let origin = buffer.fileOrigin { ProjectFileOriginLabel(origin) }
                            let prefix = if buffer.fileOrigin == .browserImport { "" }
                                else if isDraft { "Draft · " }
                                else if isSource { "" }
                                else { "Detached copy · " }
                            Text(prefix + location.text)
                                .lineLimit(1).truncationMode(.middle)
                                .help(location.detail)
                                .accessibilityLabel("Location, \(location.accessibility)")
                            Spacer(minLength: 4)
                            NativeEditorFileToolbarActions(workspace: workspace, pane: pane, buffer: buffer)
                        }
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                        .padding(.horizontal, 12).frame(minHeight: 28)
                    }
                    if isGitConflict(buffer) {
                        NativeGitConflictEditorBar(buffer: buffer)
                        Divider()
                    }
                    NativeEditorHost(session: buffer.session, fileName: buffer.displayName, focusRequestID: focusRequestID,
                        isFocusRequestCurrent: { requestID in
                            !workspace.quickOpen.isPresented && !workspace.isInputFrozen && !workspace.hasPendingConfirmation &&
                                workspace.projects?.editors.pane(paneID: pane.paneID) === pane &&
                                pane.selectedBuffer === buffer && workspace.isPaneVisible(pane.paneID) &&
                                workspace.keyboardFocusRequest?.paneID == pane.paneID &&
                                workspace.keyboardFocusRequest?.requestID == requestID
                        },
                        onFocus: { workspace.recordKeyboardFocus(pane.paneID) })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel(Text(verbatim: "\(editorTitle), \(buffer.displayName)"))
                    if let status = buffer.session.statusMessage {
                        Text(status).font(.caption).foregroundStyle(Spectrum.warning)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                    sourceSaveStatus(buffer)
                    exportStatus(buffer.copyExport)
                    if showsProblems {
                        Divider()
                        NativeEditorProblemsView(snapshot: problems, fileName: buffer.displayName,
                            onSelect: { reportID, itemIndex in
                                guard !workspace.isInputFrozen, !workspace.hasPendingConfirmation,
                                      workspace.isPaneVisible(pane.paneID),
                                      workspace.projects?.editors.panes[pane.paneID] === pane,
                                      pane.selectedBuffer === buffer,
                                      workspace.projects?.languageServices?.selectDiagnostic(bufferID: buffer.id,
                                          reportID: reportID, itemIndex: itemIndex) == true else { return }
                                workspace.focus(pane.paneID)
                            }, onClose: {
                                showsProblems = false
                                workspace.focus(pane.paneID)
                            })
                            .frame(height: 180)
                    }
                    Divider()
                    HStack(spacing: 4) {
                        NativeEditorStatusBar(session: buffer.session)
                        let languageAction = workspace.languageServiceAction(pane: pane)
                        NativeLanguageServiceControl(
                            phase: workspace.projects?.languageServices?.phase,
                            canEnable: workspace.canEnableLanguageService(languageAction),
                            canStop: workspace.canStopLanguageService(languageAction),
                            onEnable: { workspace.enableLanguageService(languageAction) },
                            onStop: { workspace.stopLanguageService(languageAction) })
                        Button {
                            showsProblems.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.bubble")
                                Text("Problems")
                                if problems.state == .ready {
                                    Text("\(problems.rows.count)").monospacedDigit()
                                }
                            }
                        }
                        .buttonStyle(.plain).font(.caption)
                        .foregroundStyle(showsProblems ? Spectrum.text : Spectrum.secondary)
                        .focused($focusedControl, equals: .problems)
                        .accessibilityLabel("\(showsProblems ? "Hide" : "Show") Problems for \(buffer.displayName)")
                        .help("Show diagnostics for the current file")
                        .padding(.trailing, 10)
                    }
                }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "curlybraces").font(.system(size: 34, weight: .light)).foregroundStyle(Spectrum.accent)
                    Text("Start coding").font(.title2.weight(.medium))
                    Text("Open a file from Explorer, or create a new file.")
                        .font(.callout).foregroundStyle(Spectrum.secondary).multilineTextAlignment(.center)
                    Button("New File") { workspace.createNewFile(paneID: pane.paneID) }
                        .disabled(!workspace.canCreateNewFile)
                    Text("⌥⌘N  New File     ⌘S  Save     ⌘F  Find")
                        .font(.caption).foregroundStyle(Spectrum.secondary)
                }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: pane.selectedBufferID) { _, _ in
            // Selecting a draft/tab supersedes only this pane's settled preview.
            // A read still in flight keeps its own cancellation/cleanup lifetime;
            // direct-open transfer has already consumed its preview synchronously.
            if let preview = activePreview, preview.state == .preview || preview.state == .failed {
                preview.closePreview()
            }
        }
        .onChange(of: focusedControl) { _, value in
            if value != nil { workspace.recordKeyboardFocus(pane.paneID) }
        }
        .onChange(of: workspace.editorProblemsRevealRequest, initial: true) { _, request in
            guard let request, request.paneID == pane.paneID,
                  request.bufferID == pane.selectedBufferID,
                  workspace.canShowFocusedProblems else { return }
            showsProblems = true
            focusedControl = .problems
        }
    }

    /// Always derived from the buffer's own retained identity, never from the
    /// currently selected project, so a tab kept from another project stays
    /// truthfully labelled after switching.
    static func pathPresentation(_ buffer: EditorBufferStore, in pane: EditorPaneStore) -> EditorSourcePathPresentation.Label {
        let item = pathItem(buffer)
        return EditorSourcePathPresentation.label(
            origin: EditorSourcePathPresentation.origin(hasSource: buffer.document.source != nil,
                                                        isAdmittedSource: pane.isAdmittedSourceEditor(buffer.id)),
            item: item,
            peers: pane.buffers.map(pathItem))
    }

    private static func pathItem(_ buffer: EditorBufferStore) -> EditorSourcePathPresentation.Item {
        EditorSourcePathPresentation.Item(
            id: buffer.id,
            capturedPath: buffer.capturedSourceDisplayPath,
            relativePath: buffer.document.source?.relativePath,
            displayName: buffer.displayName)
    }

    private var activePreview: ProjectFilePreviewStore? {
        guard let preview = workspace.projects?.filePreview,
              ProjectFilePreviewPresentation.showsSurface(state: preview.state, ownerPaneID: preview.ownerPaneID, paneID: pane.paneID) else { return nil }
        return preview
    }

    private var focusRequestID: UUID? {
        guard workspace.keyboardFocusRequest?.paneID == pane.paneID else { return nil }
        return workspace.keyboardFocusRequest?.requestID
    }

    private func isGitConflict(_ buffer: EditorBufferStore) -> Bool {
        guard pane.isAdmittedSourceEditor(buffer.id), let source = buffer.document.source,
              let git = workspace.git.sessions[pane.paneID], git.isCurrent,
              let receipt = git.receipt, receipt.selection == workspace.projects?.selection else { return false }
        let path = source.relativePath.components.map(\.bytes)
        return source.rootIdentity == receipt.selection.rootIdentity &&
            receipt.status.entries.contains { $0.kind == .unmerged && $0.path.bytes.split(separator: 47).map { Data($0) } == path }
    }

    @ViewBuilder private func sourceSaveStatus(_ buffer: EditorBufferStore) -> some View {
        if let saves = workspace.projects?.sourceSaves, saves.bufferID == buffer.id {
            HStack(alignment: .top, spacing: 8) {
                switch saves.state {
                case .idle:
                    EmptyView()
                case .preparing, .choosingFolder, .saving, .cancelling:
                    ProgressView().controlSize(.small)
                    Text(saves.state == .preparing ? "Preparing Save…" : saves.state == .choosingFolder ? "Choose the project folder to save this file." : saves.state == .cancelling ? "Finishing cancellation…" : "Saving…")
                case .saved:
                    Label(buffer.isModified ? "Saved earlier changes; newer edits are unsaved." : "Saved", systemImage: "checkmark.circle")
                        .foregroundStyle(Spectrum.success)
                case .cancelled:
                    Text("Save cancelled. Your edits are retained.")
                case .needsProjectAccess:
                    Text("Enable project editing to save this file. Your unsaved edits are retained.")
                        .foregroundStyle(Spectrum.warning)
                case .conflict:
                    VStack(alignment: .leading, spacing: 6) {
                        Text("File changed on disk. Your draft is still open.")
                            .foregroundStyle(Spectrum.warning)
                        Button("Open Disk Version") { workspace.openDiskVersion(of: buffer, paneID: pane.paneID) }
                            .help("Open the current file in a new tab to compare it with your draft.")
                            .accessibilityIdentifier("editor.sourceSave.openDiskVersion")
                    }
                case .failed:
                    Text("Save did not complete. The source or access may have changed. Reopen the file to compare.")
                        .foregroundStyle(Spectrum.warning)
                case .uncertain, .uncertaintyAcknowledged:
                    VStack(alignment: .leading, spacing: 6) {
                        Text("The file may have changed. Your edits are retained and this editor was not marked saved.")
                            .foregroundStyle(Spectrum.warning)
                        if saves.needsReview {
                            Button("Keep Draft and Dismiss") { saves.acknowledgeReview() }
                                .help("Keep this editor open and allow normal close review. Recovery data is retained.")
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder private func exportStatus(_ copyExport: EditedCopyExportStore) -> some View {
        switch copyExport.phase {
        case .idle, .choosing:
            EmptyView()
        case .writing:
            ProgressView().controlSize(.small)
                .accessibilityLabel(copyExport.purpose == .createFile ? "Creating file" : "Exporting edited copy")
        case .created(let name):
            Button { copyExport.dismissStatus() } label: {
                Label("Created \(name)", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(Spectrum.success).lineLimit(1)
            }
            .buttonStyle(.plain).help("File created. Files inside the current project stay open for editing and saving.")
        case .exported(let name):
            Button { copyExport.dismissStatus() } label: {
                Label("Exported \(name)", systemImage: "checkmark.circle.fill")
                    .font(.caption).foregroundStyle(Spectrum.success).lineLimit(1)
            }
            .buttonStyle(.plain).help("Dismiss export status")
        case .destinationExists:
            Button { copyExport.dismissStatus() } label: {
                Label("Choose a new filename", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(Spectrum.warning)
            }
            .buttonStyle(.plain).help("Fusion did not replace the existing destination")
        case .uncertain:
            Button { copyExport.dismissStatus() } label: {
                Label(copyExport.purpose == .createFile ? "Creation not verified" : "Export not verified", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(Spectrum.warning)
            }
            .buttonStyle(.plain).help(copyExport.purpose == .createFile
                                    ? "Inspect the chosen destination; a file may exist. Your draft is retained."
                                    : "Inspect the chosen destination; the source was not modified")
        }
    }
}
