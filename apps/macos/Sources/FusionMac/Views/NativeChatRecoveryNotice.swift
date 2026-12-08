import SwiftUI

struct NativeChatRecoveryNotice: View {
    let reason: String
    let isRecovering: Bool
    let retry: () -> Void
    @State private var dismissedReason: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 10) {
                if dismissedReason != reason {
                    noticeCopy.frame(minWidth: 280, alignment: .leading)
                    dismissButton
                }
                Spacer(minLength: 8)
                retryButton
            }
            VStack(alignment: .leading, spacing: 8) {
                if dismissedReason != reason {
                    HStack(alignment: .top) {
                        noticeCopy
                        Spacer(minLength: 4)
                        dismissButton
                    }
                }
                retryButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Spectrum.raised)
        .accessibilityElement(children: .contain)
        .onChange(of: reason) { _, _ in dismissedReason = nil }
        .onChange(of: isRecovering) { _, _ in dismissedReason = nil }
    }

    private var dismissButton: some View {
        Button {
            dismissedReason = reason
        } label: {
            Image(systemName: "xmark")
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss")
        .help("Dismiss")
    }

    private var noticeCopy: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(Spectrum.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Chat history is read-only")
                    .font(.caption.weight(.semibold))
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var retryButton: some View {
        Button(action: retry) {
            HStack(spacing: 5) {
                if isRecovering {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
                Text(isRecovering ? "Retrying…" : "Try Again")
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(isRecovering)
        .accessibilityLabel(isRecovering ? "Retrying chat recovery" : "Retry chat recovery")
        .accessibilityHint(reason)
        .help(reason)
    }
}
