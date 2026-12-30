import AppKit
import FusionCore
import SwiftUI

struct ChatUnfinishedResponseView: View {
    let presentation: ChatUnfinishedResponsePresentation
    let retry: () -> Void
    let retryIsEnabled: Bool
    let continueResponse: () -> Void
    let continueIsEnabled: Bool
    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var copySucceeded: Bool?
    @State private var copyFailShakeCount = 0
    @State private var showsFailureDetails = false
    @FocusState private var focusedAction: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(presentation.title, systemImage: presentation.systemImage)
                    .font(presentation.status == .cancelled ? .subheadline.weight(.semibold) : .caption.weight(.semibold))
                    .accessibilityLabel("\(presentation.title) unfinished response")
                Spacer(minLength: Spectrum.Space.sm)
            }
            if let reasoning = presentation.reasoning {
                ChatThinkingView(reasoning: reasoning)
            }
            if !presentation.content.isEmpty {
                ChatMessageContentView(source: presentation.content, isStreaming: false)
            }
            HStack(spacing: Spectrum.Space.sm) {
                if let details = presentation.failureDetails {
                    Button { showsFailureDetails.toggle() } label: {
                        Label("Answer details", systemImage: "ellipsis").labelStyle(.iconOnly)
                    }
                    .buttonStyle(ChatAnswerActionStyle())
                    .focusable()
                    .focused($focusedAction, equals: "details")
                    .focusEffectDisabled()
                    .fusionKeyboardFocusRing(isFocused: focusedAction == "details", cornerRadius: Spectrum.Radius.md)
                    .accessibilityLabel("Answer details")
                    .accessibilityIdentifier("chat.answerDetails")
                    .popover(isPresented: $showsFailureDetails) {
                        Text(details).font(.caption).textSelection(.enabled)
                            .padding(Spectrum.Space.lg).frame(width: 320)
                    }
                }
                if !presentation.content.isEmpty {
                    Button {
                        let ok = Self.copy(presentation.content)
                        copySucceeded = ok
                        if !ok { copyFailShakeCount += 1 }
                    } label: {
                        Label {
                            Text(copySucceeded == true ? "Copied" : "Copy")
                        } icon: {
                            FusionIconSwapView(
                                systemName: copySucceeded == true ? "checkmark" : "doc.on.doc",
                                reduceMotion: reduceMotion
                            )
                        }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(ChatAnswerActionStyle())
                    .focusable()
                    .focused($focusedAction, equals: "copy")
                    .focusEffectDisabled()
                    .fusionKeyboardFocusRing(isFocused: focusedAction == "copy", cornerRadius: Spectrum.Radius.md)
                    .fusionErrorShake(trigger: copyFailShakeCount)
                    .accessibilityLabel(copySucceeded == true ? "Unfinished response copied" : "Copy unfinished response")
                    .help("Copy the answer text")
                }
                if presentation.isRetryEligible {
                    if presentation.offersContinue {
                        Button("Continue", action: continueResponse)
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .disabled(!continueIsEnabled)
                            .accessibilityHint("Sends Continue as a new turn with the saved partial answer as context.")
                    }
                    Button("Retry", systemImage: "arrow.clockwise", action: retry)
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .focusable()
                        .focused($focusedAction, equals: "retry")
                        .focusEffectDisabled()
                        .fusionKeyboardFocusRing(isFocused: focusedAction == "retry", cornerRadius: Spectrum.Radius.sm)
                        .disabled(!retryIsEnabled)
                        .accessibilityHint("Retries the same message in this chat. Previous attempts remain available above the response.")
                }
            }
            if let hint = presentation.recoveryActionHint(retryIsEnabled: retryIsEnabled,
                                                         continueIsEnabled: continueIsEnabled) {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("\(presentation.providerText) · \(presentation.modelText)")
                .font(presentation.status == .cancelled ? .subheadline.weight(.medium) : .caption)
                .foregroundStyle(presentation.status == .cancelled ? Color.primary : Color.secondary)
                .textSelection(.enabled)
            Text(presentation.detail)
                .font(presentation.status == .cancelled ? .subheadline : .caption)
                .foregroundStyle(presentation.status == .cancelled ? Color.primary : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if copySucceeded == false {
                Text("Could not copy the text. Try again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spectrum.Space.md)
        .background(Spectrum.raised.opacity(0.65), in: RoundedRectangle(cornerRadius: Spectrum.Radius.panel, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.panel, style: .continuous)
                .strokeBorder(Spectrum.subtleSeparator)
        }
        .accessibilityElement(children: .contain)
        .onChange(of: presentation) { _, _ in copySucceeded = nil }
    }

    /// The only AppKit boundary: a user-initiated exact-text clipboard write.
    /// Tests supply a unique pasteboard and never inspect the user's clipboard.
    @MainActor
    static func copy(_ content: String, to pasteboard: NSPasteboard? = nil) -> Bool {
        let target = pasteboard ?? .general
        target.clearContents()
        return target.setString(content, forType: .string)
    }
}
