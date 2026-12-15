import AppKit
import FusionCore
import SwiftUI

struct ChatUnfinishedResponseView: View {
    let presentation: ChatUnfinishedResponsePresentation
    let retry: () -> Void
    let retryIsEnabled: Bool
    let continueResponse: () -> Void
    let continueIsEnabled: Bool
    @State private var copySucceeded: Bool?
    @State private var showsFailureDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label(presentation.title, systemImage: presentation.systemImage)
                    .font(.caption.weight(.semibold))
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
                    .buttonStyle(ChatAnswerActionStyle()).focusable()
                    .accessibilityLabel("Answer details")
                    .accessibilityIdentifier("chat.answerDetails")
                    .popover(isPresented: $showsFailureDetails) {
                        Text(details).font(.caption).textSelection(.enabled)
                            .padding(Spectrum.Space.lg).frame(width: 320)
                    }
                }
                if !presentation.content.isEmpty {
                    Button {
                        copySucceeded = Self.copy(presentation.content)
                    } label: {
                        Label(copySucceeded == true ? "Copied" : "Copy",
                              systemImage: copySucceeded == true ? "checkmark" : "doc.on.doc")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(ChatAnswerActionStyle())
                    .focusable()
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
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text(presentation.detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if copySucceeded == false {
                Text("Could not copy the text. Try again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.separator.opacity(0.6)) }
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
