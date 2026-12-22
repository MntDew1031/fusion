import os
import SwiftUI

enum ChatStreamingPerformance {
    private static let log = OSLog(subsystem: "com.obsidian-raven.fusion.mac.app", category: .pointsOfInterest)

    static func interval<T>(_ name: StaticString, _ action: () -> T) -> T {
        guard log.signpostsEnabled else { return action() }
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id)
        defer { os_signpost(.end, log: log, name: name, signpostID: id) }
        return action()
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    @MainActor static var bodyEvaluated: ((String) -> Void)?
#endif
}

struct ChatStreamingTextLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        ChatStreamingPerformance.interval("Streaming message text measure") {
            subviews.first?.sizeThatFits(proposal) ?? .zero
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        ChatStreamingPerformance.interval("Streaming message text placement") {
            subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
        }
    }
}

struct StreamingChatMessage: View {
    let message: NativeStreamingChatMessage
    let proseSize: CGFloat
    var browserSources: [ChatMarkdownDocument.Source] = []
    var thinkingExpansion: Binding<Bool?>? = nil
    var onOpenWebLink: ((URL) -> Void)? = nil
    let didUpdate: () -> Void

    var body: some View {
        let text = message.text
        if !text.isEmpty || message.reasoning != nil {
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                if let reasoning = message.reasoning {
                    ChatThinkingView(reasoning: reasoning, expansion: thinkingExpansion, isStreaming: true,
                        startedAt: message.startedAt)
                }
                if !text.isEmpty {
                    ChatStreamingTextLayout {
                        ChatMessageContentView(source: text, isStreaming: true, browserSources: browserSources,
                            onOpenWebLink: onOpenWebLink)
                            .font(.system(size: proseSize))
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Fusion message")
            .fusionMessageArrival(shouldAnimate: true)
            .onChange(of: message.revision, initial: true) { _, _ in didUpdate() }
        }
    }
}
