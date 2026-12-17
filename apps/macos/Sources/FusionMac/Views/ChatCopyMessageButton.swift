import SwiftUI

/// Each message owns its feedback. No clipboard activity occurs until clicked.
struct ChatCopyMessageButton: View {
    let content: String
    var isIconOnly = false
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var copiedContent: String?
    @State private var failedContent: String?

    private var didCopyCurrentText: Bool { copiedContent == content }
    private var didFailCurrentText: Bool { failedContent == content }

    var body: some View {
        if isIconOnly {
            copyButton.labelStyle(.iconOnly).buttonStyle(ChatAnswerActionStyle()).focusable()
        } else {
            copyButton.buttonStyle(.borderless).controlSize(.small).font(.caption).foregroundStyle(.secondary)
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
            }
        } label: {
            Label {
                Text(didCopyCurrentText ? "Copied" : didFailCurrentText ? "Try Copy Again" : "Copy")
            } icon: {
                Image(systemName: didCopyCurrentText ? "checkmark" : "doc.on.doc")
                    .contentTransition(FusionMotion.symbolTransition(reduceMotion: reduceMotion))
                    .animation(FusionMotion.animation(entering: didCopyCurrentText, reduceMotion: reduceMotion),
                               value: didCopyCurrentText)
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
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(.system(size: Spectrum.Metric.actionIcon))
                .foregroundStyle(Spectrum.tertiary)
                .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                .background(isHovered || configuration.isPressed ? Spectrum.interactive : Color.clear,
                            in: RoundedRectangle(cornerRadius: Spectrum.Radius.md))
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}
