import SwiftUI

/// Shared file tabs for the primary editor and the contextual Code toolbar.
struct NativeEditorTabStrip: View {
    let workspace: WorkspaceStore
    let pane: EditorPaneStore
    var onSelect: () -> Void = {}
    private enum Focus: Hashable { case select(UUID), close(UUID) }
    @FocusState private var focused: Focus?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(pane.buffers) { buffer in
                        let location = NativeEditorPaneView.pathPresentation(buffer, in: pane)
                        let origin = buffer.fileOrigin
                        HStack(spacing: 5) {
                            Button {
                                guard !workspace.isInputFrozen else { return }
                                do {
                                    try pane.select(buffer.id)
                                    activePreview?.closePreview()
                                    onSelect()
                                    workspace.focus(pane.paneID)
                                } catch { workspace.errorMessage = error.localizedDescription }
                            } label: {
                                HStack(spacing: 5) {
                                    if buffer.isModified { Image(systemName: "circle.fill").font(.system(size: 6)) }
                                    Text(location.tabText).lineLimit(1)
                                    if let origin {
                                        Label(origin.title, systemImage: origin.icon)
                                            .font(.caption2).foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }.frame(maxWidth: 190)
                            }
                            .buttonStyle(.plain)
                            .focused($focused, equals: .select(buffer.id))
                            .help([origin?.detail, location.detail].compactMap { $0 }.joined(separator: "\n"))
                            .accessibilityLabel(tabAccessibilityLabel(location, buffer: buffer))
                            Button { workspace.requestTabClose(paneID: pane.paneID, bufferID: buffer.id) } label: {
                                Image(systemName: "xmark").font(.caption)
                            }
                            .buttonStyle(.plain).frame(width: 28, height: 28).contentShape(Rectangle())
                            .focused($focused, equals: .close(buffer.id))
                            .accessibilityLabel("Close \(location.tabText), \(location.accessibility)")
                            .disabled(workspace.hasPendingConfirmation)
                        }
                        .padding(.horizontal, Spectrum.Space.sm).frame(height: 30)
                        .background(pane.selectedBufferID == buffer.id && activePreview == nil ? Spectrum.selection : .clear,
                                    in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
                        .padding(.vertical, 3)
                        .padding(.leading, 2)
                        .id(buffer.id)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onChange(of: pane.selectedBufferID, initial: true) { _, selected in
                if let selected { proxy.scrollTo(selected) }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { _ in
                if let selected = pane.selectedBufferID { proxy.scrollTo(selected) }
            }
        }
        .font(.system(size: Spectrum.TypeSize.control, weight: .medium))
        .onChange(of: focused) { _, value in
            if value != nil { workspace.recordKeyboardFocus(pane.paneID) }
        }
    }

    private func tabAccessibilityLabel(_ location: EditorSourcePathPresentation.Label, buffer: EditorBufferStore) -> String {
        let status: String
        if buffer.isModified { status = "unsaved changes" }
        else if buffer.fileOrigin == .browserImport { status = "snapshot copy" }
        else if buffer.document.source == nil { status = "new draft" }
        else { status = pane.isAdmittedSourceEditor(buffer.id) ? "source file, no unsaved changes" : "detached copy, no edits" }
        return [location.tabText, status, location.accessibility, buffer.fileOrigin?.title]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private var activePreview: ProjectFilePreviewStore? {
        guard let preview = workspace.projects?.filePreview,
              ProjectFilePreviewPresentation.showsSurface(state: preview.state, ownerPaneID: preview.ownerPaneID,
                                                          paneID: pane.paneID) else { return nil }
        return preview
    }
}
