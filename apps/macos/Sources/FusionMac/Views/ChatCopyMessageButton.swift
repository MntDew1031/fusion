import SwiftUI

/// Each message owns its feedback. No clipboard activity occurs until clicked.
struct ChatCopyMessageButton: View {
    let content: String
    var isIconOnly = false
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var copiedContent: String?
    @State private var failedContent: String?
    @State private var failShakeCount = 0
    @FocusState private var isButtonFocused: Bool

    private var didCopyCurrentText: Bool { copiedContent == content }
    private var didFailCurrentText: Bool { failedContent == content }

    var body: some View {
        if isIconOnly {
            copyButton
                .labelStyle(.iconOnly)
                .buttonStyle(ChatAnswerActionStyle())
                .focusable()
                .focused($isButtonFocused)
                .focusEffectDisabled()
                .fusionKeyboardFocusRing(isFocused: isButtonFocused, cornerRadius: Spectrum.Radius.md)
                .fusionErrorShake(trigger: failShakeCount)
        } else {
            copyButton
                .buttonStyle(.borderless)
                .controlSize(.small)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fusionErrorShake(trigger: failShakeCount)
        }
    }

    private var copyButton: some View {
        Button {
            if ChatUnfinishedResponseView.copy(content) {
                copiedContent = content
                failedContent = nil
            } else {
                copiedContent = nil
                failedContent = content
                failShakeCount += 1
            }
        } label: {
            Label {
                Text(didCopyCurrentText ? "Copied" : didFailCurrentText ? "Try Copy Again" : "Copy")
            } icon: {
                FusionIconSwapView(
                    systemName: didCopyCurrentText ? "checkmark" : "doc.on.doc",
                    reduceMotion: reduceMotion
                )
            }
        }
        .accessibilityLabel(didCopyCurrentText ? "Message copied" : didFailCurrentText ? "Copy failed. Try copying message again" : "Copy message")
        .help("Copy the complete message, including Markdown formatting")
        .onChange(of: content) { _, _ in
            copiedContent = nil
            failedContent = nil
        }
    }
}

struct ChatAnswerActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ChatAnswerActionTarget(configuration: configuration)
    }

    private struct ChatAnswerActionTarget: View {
        let configuration: Configuration
        @Environment(\.fusionReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(.system(size: Spectrum.Metric.actionIcon))
                .foregroundStyle(isHovered ? Spectrum.secondary : Spectrum.tertiary)
                .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                .background(isHovered || configuration.isPressed ? Spectrum.interactive : Color.clear,
                            in: RoundedRectangle(cornerRadius: Spectrum.Radius.md, style: .continuous))
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isHovered)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}
