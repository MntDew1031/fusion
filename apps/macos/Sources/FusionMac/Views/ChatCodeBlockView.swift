import AppKit
import SwiftUI

/// A horizontally scrollable code card for inert transcript text.
struct ChatCodeBlockView: View {
    let language: String?
    let content: String
    var pasteboard: NSPasteboard? = nil
    var prepareRun: (@MainActor (ShellSnippet) async -> PreparedShellSnippet?)? = nil
    var run: ((PreparedShellSnippet) -> Void)? = nil
    var apply: (() -> Void)? = nil

    @Environment(\.fusionReduceMotion) private var reduceMotion
    @State private var copySucceeded: Bool?
    @State private var copyFailShakeCount = 0
    @State private var runReview: PreparedShellSnippet?
    @State private var preparingRun = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Spectrum.subtleSeparator.frame(height: 1)
            ScrollView(.horizontal) {
                Text(content)
                    .font(.system(size: Spectrum.TypeSize.small, design: .monospaced))
                    .textSelection(.enabled)
                    // Preserve every line when a user bubble proposes a compressed height.
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(Spectrum.Space.md)
            }
        }
        .background(Spectrum.raised)
        .clipShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
        .overlay {
            RoundedRectangle(cornerRadius: Spectrum.Radius.lg).strokeBorder(Spectrum.subtleSeparator)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(codeBlockAccessibilityLabel)
        .onChange(of: content) { _, _ in
            // Reset feedback immediately when content changes (e.g. streaming or edit)
            // so Copied never describes newer uncopied text.
            copySucceeded = nil
            runReview = nil
        }
    }

    private var headerBar: some View {
        HStack(alignment: .center, spacing: Spectrum.Space.sm) {
            if let formattedLanguage {
                Text(formattedLanguage)
                    .font(.system(size: Spectrum.TypeSize.caption, weight: .medium))
                    .foregroundStyle(Spectrum.subtleText)
                    .accessibilityLabel("Language: \(formattedLanguage)")
            }
            Spacer(minLength: 8)
            Button {
                let ok = Self.copy(content, to: pasteboard)
                copySucceeded = ok
                if !ok { copyFailShakeCount += 1 }
            } label: {
                Label {
                    Text(copyButtonTitle)
                } icon: {
                    FusionIconSwapView(systemName: copyButtonSystemImage, reduceMotion: reduceMotion)
                }
                .font(.system(size: Spectrum.TypeSize.caption, weight: .medium))
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(copyButtonForegroundStyle)
            .fusionErrorShake(trigger: copyFailShakeCount)
            .accessibilityLabel(copyButtonAccessibilityLabel)
            .help(copyButtonHelpText)
            if let prepareRun, let run, let snippet = ShellSnippet(code: content, language: language) {
                Button("Run", systemImage: "play") {
                    guard !preparingRun else { return }
                    preparingRun = true
                    let source = content
                    Task { @MainActor in
                        let review = await prepareRun(snippet)
                        preparingRun = false
                        if content == source { runReview = review }
                    }
                }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(preparingRun)
                    .accessibilityIdentifier("chat.code.run")
                    .popover(isPresented: Binding(get: { runReview != nil }, set: { if !$0 { runReview = nil } })) {
                        if let review = runReview {
                            ReviewedShellSnippetView(review: review, confirmIdentifier: "chat.code.confirmRun",
                                cancel: { runReview = nil }, run: {
                                    runReview = nil
                                    run(review)
                                })
                        }
                    }
            }
            if let apply {
                Button("Review Changes", systemImage: "doc.badge.plus", action: apply)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .accessibilityIdentifier("chat.code.apply")
            }
        }
        .padding(.horizontal, Spectrum.Space.md)
        .padding(.vertical, Spectrum.Space.sm)
    }

    private var codeBlockAccessibilityLabel: String {
        if let formattedLanguage {
            return "\(formattedLanguage) code block"
        } else {
            return "Code block"
        }
    }

    private var copyButtonTitle: String {
        switch copySucceeded {
        case .some(true): return "Copied"
        case .some(false): return "Copy failed"
        case .none: return "Copy"
        }
    }

    private var copyButtonSystemImage: String {
        switch copySucceeded {
        case .some(true): return "checkmark"
        case .some(false): return "exclamationmark.triangle"
        case .none: return "doc.on.doc"
        }
    }

    private var copyButtonAccessibilityLabel: String {
        switch copySucceeded {
        case .some(true):
            if let formattedLanguage {
                return "Copied \(formattedLanguage) code to clipboard"
            }
            return "Code copied to clipboard"
        case .some(false):
            return "Failed to copy code"
        case .none:
            if let formattedLanguage {
                return "Copy \(formattedLanguage) code"
            }
            return "Copy code"
        }
    }

    private var copyButtonHelpText: String {
        switch copySucceeded {
        case .some(true): return "Code copied to clipboard"
        case .some(false): return "Failed to copy code. Try again."
        case .none: return "Copy code to clipboard"
        }
    }

    private var formattedLanguage: String? {
        guard let language else { return nil }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.uppercased()
    }

    private var copyButtonForegroundStyle: Color {
        switch copySucceeded {
        case .some(true): return Spectrum.success
        case .some(false): return Spectrum.danger
        case .none: return Spectrum.subtleText
        }
    }

    // MARK: - AppKit Clipboard Write Boundary

    /// The only AppKit boundary: a user-initiated exact-text clipboard write.
    /// Tests supply a unique pasteboard and never inspect the user's clipboard.
    @MainActor
    static func copy(_ content: String, to pasteboard: NSPasteboard? = nil) -> Bool {
        let target = pasteboard ?? .general
        target.clearContents()
        return target.setString(content, forType: .string)
    }
}
