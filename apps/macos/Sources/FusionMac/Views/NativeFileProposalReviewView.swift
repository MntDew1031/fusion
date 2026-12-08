import SwiftUI

/// A bounded native review of retained inert text. Actions never write files.
struct NativeFileProposalReviewView: View {
    let proposal: NativeFileAssistanceStore.ReviewPresentation
    let isEnabled: Bool
    let apply: () -> Void
    let discard: () -> Void
    @State private var showOriginal = false

    private var shownText: String { showOriginal ? proposal.beforeText ?? "" : proposal.proposedText }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label(proposal.mode == .create ? "New file proposal" : "Proposed edit", systemImage: "doc.text")
                    .font(.headline)
                Spacer()
                Text(proposal.mode == .create ? proposal.suggestedName ?? "New File" : proposal.displayName)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if proposal.beforeText != nil {
                Picker("Review text", selection: $showOriginal) {
                    Text("Original").tag(true)
                    Text("Proposed").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Choose original or proposed file text")
            }
            ScrollView([.horizontal, .vertical]) {
                Text(shownText.isEmpty ? "Empty file" : shownText)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(shownText.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .accessibilityLabel(shownText.isEmpty ? "Empty file" : shownText)
            }
            .frame(minHeight: 90, maxHeight: 260)
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            Text(proposal.mode == .create
                ? "Opens an unsaved draft. Choose Create File when you are ready."
                : "Applies one undoable editor change. Use Save when you are ready.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Discard", action: discard).disabled(!isEnabled)
                Spacer()
                Button(proposal.mode == .create ? "Open Draft" : "Apply to Editor", action: apply)
                    .buttonStyle(.borderedProminent)
                    .disabled(!isEnabled)
                    .accessibilityHint("Changes only the editor. Does not save a file.")
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("File proposal review")
        .onExitCommand { if isEnabled { discard() } }
    }
}
