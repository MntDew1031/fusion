import SwiftUI

/// Reusable real-field token limit input with visible outline/background,
/// label on the left, monospaced value + "tokens" unit, placeholder, explanation,
/// and field-level validation message.
@MainActor
struct NativeTokenLimitFieldRow: View {
    let label: String
    @Binding var text: String
    let placeholder: String
    let explanation: String
    var errorMessage: String? = nil
    var accessibilityID: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: Spectrum.Space.md) {
                Text(label)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Spectrum.text)
                    .frame(minWidth: 120, alignment: .leading)
                Spacer(minLength: Spectrum.Space.xs)
                HStack(spacing: 6) {
                    TextField(label, text: Binding(
                        get: { NativeModelLimitCopy.displayTokens(text) },
                        set: { text = NativeModelLimitCopy.storageTokens($0) }
                    ), prompt: Text(placeholder).foregroundColor(Spectrum.subtleText))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .font(.system(.callout, design: .monospaced))
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .frame(width: 96)
                        .accessibilityLabel("\(label) in tokens")
                        .accessibilityIdentifier(accessibilityID ?? "")
                    Text("tokens")
                        .font(.caption)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Spectrum.surface,
                            in: RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous)
                        .strokeBorder(errorMessage != nil ? Spectrum.warning : Spectrum.subtleSeparator, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(explanation)
                .font(.caption)
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Shared wording & validation helpers for Context window and Space for the reply.
enum NativeModelLimitCopy {
    static let contextLabel = "Context window"
    static let replyLabel = "Space for the reply"
    static let contextExplanation = "How much text this model can read at once, including your message, files and tools. Leave empty to use the server's value."
    static let replyExplanation = "Space kept free for the answer. Leave empty for automatic."
    static let defaultContextExplanation = "How much text this model can read at once, including your message, files and tools. Leave empty to let Fusion assume a size."

    /// Shows a stored number with thousands separators (32,768); other text is shown as typed.
    static func displayTokens(_ text: String) -> String {
        let digits = storageTokens(text)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(digits) else { return text }
        return value.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))
    }

    /// Removes grouping separators so saved values stay plain digits.
    static func storageTokens(_ text: String) -> String {
        text.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: " ", with: "")
    }
    static let defaultLimitsExplanation = "Used only when a model has no limit of its own and its server does not report one. Set limits for one model under Edit."

    static func contextError(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if case .success = NativeModelEndpoint.parseUserContextLimit(trimmed) { return nil }
        return "Enter a number between \(NativeModelContextCapacity.minimumLimit.formatted()) and \(NativeModelContextCapacity.maximumLimit.formatted()), or leave empty."
    }

    static func replyError(_ text: String, maximum: Int = 32_768) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.allSatisfy({ (48...57).contains($0) }),
           let value = Int(trimmed), (64...maximum).contains(value) {
            return nil
        }
        return "Enter a number between 64 and \(maximum.formatted()), or leave empty."
    }

    /// The context size a model uses when it has no limit of its own and its server reports none.
    static func automaticContext(generalDefault: Int?) -> (value: Int, fromDefaultLimits: Bool) {
        if let generalDefault { return (generalDefault, true) }
        return (NativeModelContextCapacity.fallbackLimit, false)
    }

    static func rowSummary(userContext: Int?, reportedContext: Int?, serverLabel: String, generalDefault: Int? = nil, ollama: Bool = false) -> String {
        if let userContext {
            return "Context: \(userContext.formatted()), set by you"
        }
        if let reportedContext {
            return "Context: Automatic, \(reportedContext.formatted()) reported by \(serverLabel)"
        }
        let automatic = automaticContext(generalDefault: generalDefault)
        if automatic.fromDefaultLimits {
            return "Context: Automatic, \(automatic.value.formatted()) from Default limits"
        }
        if ollama {
            // Fusion asks Ollama for this size with options.num_ctx on /api/chat.
            return "Context: Automatic, \(max(automatic.value, NativeModelContextCapacity.fallbackLimit).formatted()) requested from Ollama"
        }
        return "Context: Automatic, \(automatic.value.formatted()) assumed until the server reports a size"
    }
}

/// Pure Save-button state helper for Default limits (testable without UI hosting).
struct NativeDefaultLimitsDraftState: Equatable {
    var savedContext: String
    var savedReply: String
    var context: String
    var reply: String
    var didSave: Bool = false

    var contextError: String? { NativeModelLimitCopy.contextError(context) }
    var replyError: String? { NativeModelLimitCopy.replyError(reply, maximum: 65_536) }
    var hasChanges: Bool {
        context.trimmingCharacters(in: .whitespacesAndNewlines) != savedContext.trimmingCharacters(in: .whitespacesAndNewlines)
            || reply.trimmingCharacters(in: .whitespacesAndNewlines) != savedReply.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var canSave: Bool { hasChanges && contextError == nil && replyError == nil }
}

/// Edits the route selected when Models settings opened. A changed chat or
/// model revision cannot redirect a draft into another chat or the default.
@MainActor
struct NativeChatModelLimitsSettingsSection: View {
    let selection: NativeChatModelSelectionStore?
    let scope: NativeSettingsModelLimitsScope
    var router: NativeSettingsWorkspaceRouter? = nil

    @State private var boundScope: NativeSettingsModelLimitsScope = .unavailable
    @State private var boundRevision: UUID?
    @State private var draft = NativeDefaultLimitsDraftState(savedContext: "", savedReply: "", context: "", reply: "")
    @State private var notice: String?

    private var choice: NativeChatModelChoice? {
        scope == .unavailable ? nil : selection?.choice(for: scope.key)
    }
    private var revision: UUID? {
        scope == .unavailable ? nil : selection?.choices(for: scope.key)?.revision
    }
    private var routeReady: Bool {
        selection?.isLoaded == true && scope != .unavailable &&
            (router?.modelLimitsScope ?? scope) == scope && choice?.provider.isSubscription == false &&
            boundScope == scope && boundRevision != nil && boundRevision == revision
    }

    var body: some View {
        Section {
            switch scope {
            case .defaultForNewChats:
                Text(NativeModelLimitCopy.defaultLimitsExplanation)
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .chat(let key):
                Text(key.isVolatile ? "This Side Chat for this session." : "This open chat only. Other chats keep their own limits.")
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
            case .unavailable:
                Text("This chat is no longer open. Open its model menu again to edit its limits.")
                    .foregroundStyle(Spectrum.warning)
            }
            if scope != .unavailable, let choice, !choice.provider.isSubscription {
                NativeTokenLimitFieldRow(
                    label: NativeModelLimitCopy.contextLabel,
                    text: Binding(
                        get: { draft.context },
                        set: { draft.context = $0; draft.didSave = false; notice = nil }
                    ),
                    placeholder: NativeModelContextCapacity.fallbackLimit.formatted(),
                    explanation: scope == .defaultForNewChats
                        ? NativeModelLimitCopy.defaultContextExplanation
                        : NativeModelLimitCopy.contextExplanation,
                    errorMessage: draft.contextError,
                    accessibilityID: "models.defaultLimits.context"
                )
                NativeTokenLimitFieldRow(
                    label: NativeModelLimitCopy.replyLabel,
                    text: Binding(
                        get: { draft.reply },
                        set: { draft.reply = $0; draft.didSave = false; notice = nil }
                    ),
                    placeholder: "8,192",
                    explanation: NativeModelLimitCopy.replyExplanation,
                    errorMessage: draft.replyError,
                    accessibilityID: "models.defaultLimits.reply"
                )
                HStack(spacing: Spectrum.Space.md) {
                    Button("Save", action: saveAll)
                        .buttonStyle(.bordered)
                        .disabled(!routeReady || !draft.canSave)
                        .overlay {
                            if routeReady && draft.canSave {
                                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Spectrum.accent).allowsHitTesting(false)
                                    .overlay { Text("Save").foregroundStyle(.white).allowsHitTesting(false) }
                            }
                        }
                        .accessibilityIdentifier("models.defaultLimits.save")
                    if draft.didSave && !draft.hasChanges {
                        Label("Saved", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Spectrum.success)
                            .accessibilityIdentifier("models.defaultLimits.saved")
                    }
                    if !routeReady {
                        Button("Reload current values", action: reload)
                    }
                }
            } else if scope != .unavailable, choice?.provider.isSubscription == true {
                Text("Context and reply limits are managed by this subscription.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
            } else if scope != .unavailable {
                Text("Choose a model before editing its limits.")
                    .font(.caption).foregroundStyle(Spectrum.secondary)
            }
            if let notice {
                Text(notice).font(.caption).foregroundStyle(Spectrum.warning)
            }
        } header: {
            Text(scope == .defaultForNewChats ? "Default limits" : "This chat's limits")
                .settingsAnchor(.chatLimits)
        }
        .onAppear(perform: reload)
        .onChange(of: scope) { _, _ in reload() }
        .onChange(of: revision) { _, next in
            if boundRevision != next { notice = "The model choice changed. Reload current values before saving." }
        }
    }

    private func reload() {
        boundScope = scope
        boundRevision = revision
        let savedContext = choice?.manualContextLimit.map(String.init) ?? ""
        let savedReply = choice?.maximumTurnOutputTokens.map(String.init) ?? ""
        draft = .init(savedContext: savedContext, savedReply: savedReply,
                      context: savedContext, reply: savedReply, didSave: false)
        notice = nil
    }

    private func saveAll() {
        guard routeReady else {
            notice = "The model choice changed. Reload current values before saving."
            return
        }
        guard draft.canSave else { return }
        do {
            try selection?.setContextLimit(draft.context, for: scope.key)
            try selection?.setOutputAllowance(draft.reply, for: scope.key)
            boundScope = scope
            boundRevision = revision
            let savedContext = choice?.manualContextLimit.map(String.init) ?? ""
            let savedReply = choice?.maximumTurnOutputTokens.map(String.init) ?? ""
            draft = .init(savedContext: savedContext, savedReply: savedReply,
                          context: savedContext, reply: savedReply, didSave: true)
            notice = nil
        } catch {
            notice = error.localizedDescription
        }
    }
}
