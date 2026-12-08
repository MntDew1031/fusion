import SwiftUI

/// Conflict choices edit the retained draft through the normal editor undo path.
/// The user must save before Mark Resolved can stage the disk version.
struct NativeGitConflictEditorBar: View {
    let buffer: EditorBufferStore
    @State private var selected = 0
    @State private var error: String?

    var body: some View {
        if let document = NativeGitConflictDocument(buffer.document.text) {
            let index = min(selected, document.regions.count - 1)
            let region = document.regions[index]
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Merge conflict \(index + 1) of \(document.regions.count)").font(.caption.weight(.semibold))
                    Spacer()
                    Button("Previous", systemImage: "chevron.up") { selected = max(0, index - 1) }
                        .labelStyle(.iconOnly).disabled(index == 0)
                    Button("Next", systemImage: "chevron.down") { selected = min(document.regions.count - 1, index + 1) }
                        .labelStyle(.iconOnly).disabled(index + 1 == document.regions.count)
                }
                HStack(alignment: .top, spacing: 8) {
                    regionText("Ours", document: buffer.document.text, lines: region.ours, color: Spectrum.info)
                    regionText("Theirs", document: buffer.document.text, lines: region.theirs, color: Spectrum.warning)
                }
                HStack {
                    Button("Accept Ours") { accept(.ours, document: document, index: index) }
                    Button("Accept Theirs") { accept(.theirs, document: document, index: index) }
                    Button("Accept Both") { accept(.both, document: document, index: index) }
                    Spacer()
                    Text("Save before marking resolved").font(.caption).foregroundStyle(Spectrum.secondary)
                }
                .disabled(!buffer.session.permitsEditing)
                if let error { Text(error).font(.caption).foregroundStyle(Spectrum.danger) }
            }
            .padding(10).background(Spectrum.raised)
            .accessibilityIdentifier("fusion.git.conflict-editor")
        } else if NativeGitConflictDocument.hasMarkers(buffer.document.text) {
            Text("Conflict markers are incomplete. Edit the file manually, then save before marking resolved.")
                .font(.caption).foregroundStyle(Spectrum.warning).padding(10)
        }
    }

    private func regionText(_ title: String, document: String, lines: Range<Int>, color: Color) -> some View {
        let values = document.components(separatedBy: "\n")
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold))
            Text(values[lines].joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1...6).frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(6).background(color.opacity(0.15)).cornerRadius(4)
    }

    private func accept(_ choice: NativeGitConflictDocument.Choice,
                        document: NativeGitConflictDocument, index: Int) {
        guard let text = document.accept(choice, region: index) else { return }
        do { try buffer.session.replaceText(text); error = nil }
        catch { self.error = "Could not apply this choice. Your draft is unchanged." }
    }
}
