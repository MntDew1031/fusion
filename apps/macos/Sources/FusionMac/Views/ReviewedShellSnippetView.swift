import SwiftUI

struct ReviewedShellSnippetView: View {
    let review: PreparedShellSnippet
    let confirmIdentifier: String
    let cancel: () -> Void
    let run: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(review.targetName.map { "Run on \($0)?" } ?? "Run in This Mac terminal?")
                .font(.headline)
            Text(review.projectPath)
                .font(.caption)
                .textSelection(.enabled)
                .accessibilityLabel("Working directory: \(review.projectPath)")
            ScrollView([.horizontal, .vertical]) {
                Text(review.payload).font(.system(.body, design: .monospaced))
                    .fixedSize().textSelection(.enabled)
            }
            .frame(minHeight: 50, maxHeight: 200)
            HStack {
                Button("Cancel", action: cancel)
                Spacer()
                Button("Run", action: run)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier(confirmIdentifier)
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}
