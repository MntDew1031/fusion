import SwiftUI

struct NativeEditorFileToolbarActions: View {
    let workspace: WorkspaceStore
    let pane: EditorPaneStore
    let buffer: EditorBufferStore
    private enum Focus: Hashable { case find, format, save, export }
    @FocusState private var focused: Focus?

    var body: some View {
        let formatUnavailableReason = workspace.focusedDocumentFormatUnavailableReason
        HStack(spacing: 4) {
            Button("Find…", systemImage: "magnifyingglass") {
                workspace.recordKeyboardFocus(pane.paneID)
                buffer.session.showFind()
            }
            .labelStyle(.iconOnly).help("Find in this document (\(WorkspaceShortcut.find.hint))")
            .focused($focused, equals: .find)
            Button("Format Document", systemImage: "text.alignleft") {
                workspace.formatFocusedDocument(paneID: pane.paneID, bufferID: buffer.id)
            }
            .labelStyle(.iconOnly)
            .focused($focused, equals: .format)
            .disabled(formatUnavailableReason != nil)
            .help(formatUnavailableReason ?? "Format this document without AI (\(WorkspaceShortcut.format.hint))")
            let chatTarget = workspace.projectChatContextTarget
            Button("Ask about selection", systemImage: "text.quote") {
                guard workspace.canChangeCodeCanvas(paneID: pane.paneID),
                      workspace.projects?.editors.pane(paneID: pane.paneID) === pane,
                      pane.selectedBuffer === buffer, !buffer.session.isClosed, !buffer.session.isComposing else { return }
                let text = buffer.session.document.text
                guard let range = Range(buffer.session.selectedRange, in: text), !range.isEmpty else {
                    workspace.errorMessage = "Select text in the editor first."
                    return
                }
                workspace.quoteSelectionInChat(String(text[range]), target: chatTarget)
            }
            .labelStyle(.iconOnly)
            .help("Quote selected text in Chat")
            .disabled(chatTarget == nil)
            if pane.isAdmittedSourceEditor(buffer.id) {
                Button("Add open file to Chat", systemImage: "plus") {
                    workspace.addOpenFileToChat(paneID: pane.paneID, buffer: buffer, target: chatTarget)
                }
                .labelStyle(.iconOnly)
                .help("Add a fresh, bounded copy of this project file to Chat")
                .disabled(chatTarget == nil)
                if let saves = workspace.projects?.sourceSaves, saves.isBusy, saves.bufferID == buffer.id {
                    Button("Cancel Save") { saves.cancel() }
                        .focused($focused, equals: .save)
                        .disabled(saves.state == .cancelling)
                } else {
                    Button("Save", systemImage: "square.and.arrow.down") {
                        workspace.saveSource(paneID: pane.paneID, bufferID: buffer.id)
                    }
                    .labelStyle(.iconOnly)
                    .focused($focused, equals: .save)
                    .disabled(!workspace.canSaveSource(paneID: pane.paneID, bufferID: buffer.id))
                    .help("Save this source file (⌘S) using the approved project folder")
                }
                Menu {
                    Button("Export Edited Copy…") { writeCopy() }
                        .disabled(copyWriteUnavailable)
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("More file actions")
            } else {
                Button(buffer.document.source == nil ? "Create File…" : "Export Edited Copy…",
                       systemImage: "square.and.arrow.down") { writeCopy() }
                    .labelStyle(.iconOnly)
                    .focused($focused, equals: .export)
                    .disabled(copyWriteUnavailable)
                    .help(buffer.document.source == nil
                          ? "Create a new project file and keep editing it in this tab"
                          : "Write a new copy without replacing the source or any existing file")
            }
        }
        .font(.caption).foregroundStyle(Spectrum.secondary)
        .onChange(of: focused) { _, value in
            if value != nil { workspace.recordKeyboardFocus(pane.paneID) }
        }
    }

    private func writeCopy() {
        guard !workspace.isInputFrozen, !workspace.hasPendingConfirmation,
              !buffer.session.isClosed, !buffer.session.isComposing,
              !buffer.session.isEditingSuspended, workspace.nativeCompositionIsClear() else { return }
        if buffer.document.source == nil {
            workspace.createDraftFile(paneID: pane.paneID, bufferID: buffer.id)
        } else {
            buffer.copyExport.export(bytes: buffer.document.bytesForExportedCopy(), suggestedName: buffer.displayName)
        }
    }

    private var copyWriteUnavailable: Bool {
        buffer.copyExport.isBusy || workspace.isInputFrozen || workspace.hasPendingConfirmation || buffer.session.isComposing
    }
}
