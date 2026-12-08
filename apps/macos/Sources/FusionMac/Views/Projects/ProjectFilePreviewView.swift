import SwiftUI

/// Read-only preview with explicit transfers into retained editor ownership.
struct ProjectFilePreviewView: View {
    let preview: ProjectFilePreviewStore
    let onFocus: () -> Void
    var canEditCopy = false
    var onEditCopy: (UUID, UUID) -> Void = { _, _ in }
    var canOpenInEditor = false
    var onOpenInEditor: (UUID, UUID) -> Void = { _, _ in }
    private enum ControlFocus: Hashable { case openEditor, editCopy, find, close }
    @FocusState private var focusedControl: ControlFocus?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label(preview.consent?.displayName ?? "File preview", systemImage: "doc.text")
                    .font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                if let session = preview.session, preview.state == .preview {
                    if let consent = preview.consent {
                        Button("Open in Editor") { onFocus(); onOpenInEditor(consent.id, session.document.id) }
                            .disabled(!canOpenInEditor)
                            .focused($focusedControl, equals: .openEditor)
                            .help("Open this exact preview for editing under the approved project folder")
                        Button("Edit a Copy") { onFocus(); onEditCopy(consent.id, session.document.id) }
                            .disabled(!canEditCopy)
                            .focused($focusedControl, equals: .editCopy)
                            .help("Edit an in-memory copy that can be exported to a new file. Source replacement is not available yet.")
                    }
                    Button("Find…", systemImage: "magnifyingglass") { onFocus(); session.showFind() }
                        .labelStyle(.iconOnly).help("Find in this read-only preview")
                        .focused($focusedControl, equals: .find)
                }
                Button(preview.state == .reading ? "Cancel Read" : "Close Preview") { onFocus(); preview.closePreview() }
                    .disabled(preview.state == .cancelling)
                    .focused($focusedControl, equals: .close)
            }
            .padding(.horizontal, 12).frame(height: 36)
            Divider()
            if preview.state == .preview, let session = preview.session {
                NativeEditorHost(session: session, fileName: preview.consent?.displayName, focusRequestID: session.document.id, onFocus: onFocus)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Read-only file preview")
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if preview.state == .failed {
                        Label("Preview unavailable", systemImage: "exclamationmark.triangle")
                            .font(.headline)
                        Text(preview.errorMessage ?? "The file could not be read. No partial preview was opened.")
                            .foregroundStyle(Spectrum.secondary)
                    } else {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(preview.state == .cancelling ? "Finishing cancellation…" : "Reading the selected file…")
                        }
                        Text(preview.state == .cancelling
                            ? "The preview will close when the active read and cleanup finish."
                            : "The file is shown only after the whole bounded read has been checked.")
                            .font(.caption).foregroundStyle(Spectrum.secondary)
                        if preview.state == .reading { FilePreviewSkeleton() }
                    }
                    Spacer(minLength: 0)
                }
                .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "lock")
                Text("Read-only preview · open in the editor or edit a detached copy")
                Spacer(minLength: 0)
            }
            .font(.caption).foregroundStyle(Spectrum.secondary)
            .padding(.horizontal, 12).frame(minHeight: 28)
        }
        .onChange(of: focusedControl) { _, value in if value != nil { onFocus() } }
    }
}

private struct FilePreviewSkeleton: View {
    private let widths: [CGFloat] = [0.72, 0.88, 0.54, 0.81, 0.65, 0.42, 0.77, 0.59]

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 9) {
                ForEach(widths.indices, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Spectrum.raised)
                        .frame(width: max(0, geometry.size.width * widths[index]), height: 11)
                }
                Spacer(minLength: 0)
            }.padding(.top, 8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Reading selected file")
    }
}
