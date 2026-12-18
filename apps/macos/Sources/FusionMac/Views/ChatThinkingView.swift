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
        let expanded = isExpanded.wrappedValue
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            Button { isExpanded.wrappedValue.toggle() } label: {
                HStack(spacing: Spectrum.Space.xs) {
                    if isStreaming, let startedAt {
                        TimelineView(.periodic(from: startedAt, by: 1)) { context in
                            let elapsed = ChatExecutionElapsedPresentation(
                                startedAtMilliseconds: Int64(startedAt.timeIntervalSince1970 * 1_000),
                                completedAtMilliseconds: Int64(context.date.timeIntervalSince1970 * 1_000))
                            thinkingTitle(Text("\(title) · \(elapsed.displayText)").monospacedDigit())
                        }
                    } else {
                        thinkingTitle(Text(title))
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: expanded)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(hovered ? Spectrum.secondary : Spectrum.subtleText)
                .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: hovered)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .onHover { hovered = $0 }
            .accessibilityLabel(title)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("chat.thinking")

            if expanded {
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
                    .transition(reduceMotion ? .identity : FusionMotion.reveal)
            }
        }
        .animation(FusionMotion.animation(entering: expanded, reduceMotion: reduceMotion), value: expanded)
        .font(.system(size: Spectrum.TypeSize.control))
    }

    @ViewBuilder private func thinkingTitle<V: View>(_ text: V) -> some View {
        text.fusionShimmerText(isActive: isStreaming)
    }
}
