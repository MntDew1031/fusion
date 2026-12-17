import SwiftUI

struct ChatThinkingView: View {
    static let defaultExpansionKey = "fusion.native.expandChatReasoning"

    let reasoning: String
    var expansion: Binding<Bool?>? = nil
    var isStreaming = false
    var startedAt: Date? = nil
    var defaultExpansion: Bool? = nil
    @AppStorage(Self.defaultExpansionKey) private var expandsByDefault = false
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var localExpansion: Bool?
    @State private var hovered = false

    var body: some View {
        let override = expansion ?? $localExpansion
        let isExpanded = Binding(
            get: { override.wrappedValue ?? defaultExpansion ?? expandsByDefault },
            set: { override.wrappedValue = $0 }
        )
        let title = isStreaming ? "Thinking…" : "Thought"
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            Button { isExpanded.wrappedValue.toggle() } label: {
                HStack(spacing: Spectrum.Space.xs) {
                    if isStreaming, let startedAt {
                        TimelineView(.periodic(from: startedAt, by: 1)) { context in
                            let elapsed = ChatExecutionElapsedPresentation(
                                startedAtMilliseconds: Int64(startedAt.timeIntervalSince1970 * 1_000),
                                completedAtMilliseconds: Int64(context.date.timeIntervalSince1970 * 1_000))
                            thinkingTitle(Text("\(title) · \(elapsed.displayText)"))
                        }
                    } else {
                        thinkingTitle(Text(title))
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(hovered ? Spectrum.secondary : Spectrum.subtleText)
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }
            .accessibilityLabel(title)
            .accessibilityValue(isExpanded.wrappedValue ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("chat.thinking")

            if isExpanded.wrappedValue {
                Text(reasoning)
                    .foregroundStyle(Spectrum.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, Spectrum.Space.md)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Spectrum.separator)
                            .frame(width: 1)
                            .accessibilityHidden(true)
                    }
            }
        }
        .font(.system(size: Spectrum.TypeSize.control))
    }

    @ViewBuilder private func thinkingTitle(_ text: Text) -> some View {
        if isStreaming && !reduceMotion {
            text
                .opacity(0.72)
                .overlay {
                    GeometryReader { geometry in
                        LinearGradient(colors: [.clear, Spectrum.text.opacity(0.48), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .phaseAnimator([false, true]) { highlight, forward in
                                highlight.offset(x: geometry.size.width * (forward ? 1 : -1))
                            } animation: { _ in
                                .easeInOut(duration: 0.7)
                            }
                    }
                    .mask { text }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        } else {
            text
        }
    }
}
