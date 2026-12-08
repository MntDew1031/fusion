import SwiftUI

/// Saved outcomes remain readable without reactivating their tools or grants.
struct ChatPreviousAttemptsView: View {
    let attempts: [ChatPreviousAttemptPresentation]

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
            if let warning = attempts.compactMap(\.warning).first {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(Spectrum.warning)
            }
            disclosure
        }
    }

    private var disclosure: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                if attempts.contains(where: { !$0.tools.isEmpty }) {
                    Text("Earlier tools may have changed files or run commands. Retry does not undo those effects.")
                        .font(.caption)
                        .foregroundStyle(Spectrum.warning)
                }
                ForEach(attempts) { attempt in
                    VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                        Text(attempt.status)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if let reasoning = attempt.reasoning, !reasoning.isEmpty {
                            Text("Reasoning")
                                .font(.caption.weight(.medium))
                            Text(verbatim: reasoning).textSelection(.enabled)
                        }
                        if let text = attempt.text, !text.isEmpty {
                            Text(verbatim: text).textSelection(.enabled)
                        }
                        if !attempt.tools.isEmpty {
                            ChatToolHistoryView(rows: attempt.tools)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .contain)
                }
            }
            .padding(.top, Spectrum.Space.sm)
        } label: {
            Label("Previous attempt", systemImage: "clock.arrow.circlepath")
                .font(.caption.weight(.medium))
        }
        .accessibilityIdentifier("chat.previousAttempts")
        .padding(Spectrum.Space.sm)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
    }
}
