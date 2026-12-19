import Foundation
import FusionCore

/// Display-only data from a validated durable thread. It is never an assistant
/// message, file proposal, tool result, or authority to resume an old execution.
struct ChatUnfinishedResponsePresentation: Equatable, Sendable {
    let content: String
    let reasoning: String?
    let status: NativeChatExecutionStatus
    let isTruncated: Bool
    let isInherited: Bool
    let isRetryEligible: Bool
    let providerText: String
    let modelText: String
    let failureCode: NativeChatExecutionFailureCode?
    let failureDetail: String?
    let failureDetails: String?
    let offersContinue: Bool

    var title: String {
        if failureCode == .providerOutputIncomplete { return "Model server reached its output limit" }
        if failureCode == .providerStreamDisconnected { return "Connection lost during reply" }
        return switch status {
        case .cancelled: "Stopped"
        case .error: "Failed"
        case .interrupted: "Interrupted"
        case .running, .complete: "Unfinished"
        }
    }

    var systemImage: String {
        switch status {
        case .error: "exclamationmark.triangle"
        case .interrupted: "pause.circle"
        default: "stop.circle"
        }
    }

    func recoveryActionHint(retryIsEnabled: Bool, continueIsEnabled: Bool) -> String? {
        guard isRetryEligible && offersContinue && retryIsEnabled && continueIsEnabled else { return nil }
        return "Continue uses your partial answer. Retry starts the request again."
    }

    var detail: String {
        var parts: [String] = []
        if isInherited { parts.append("Unfinished answer from the original chat.") }
        if isTruncated { parts.append("Output limit reached. This answer is incomplete.") }
        if status == .interrupted && failureDetail == nil {
            parts.append("Recovered saved text. The last part before interruption may be missing.")
        }
        if let failureDetail { parts.append(failureDetail) }
        if parts.isEmpty { parts.append("This answer did not finish.") }
        return parts.joined(separator: " ")
    }

    init?(execution: NativeChatExecutionRecord, snapshot: NativeChatResponseState?, isRetryEligible: Bool) {
        guard execution.status == .cancelled || execution.status == .error || execution.status == .interrupted,
              snapshot.map({ $0.executionID == execution.executionID }) ?? true,
              snapshot.map({ $0.sequence > 0 && !$0.content.isEmpty }) == true ||
                  execution.unfinishedReasoning != nil else { return nil }
        let separated = NativeChatReasoningContent(snapshot?.content ?? "")
        content = separated.answer; reasoning = execution.unfinishedReasoning ?? separated.reasoning
        let subscriptionChildExited = execution.status == .error && execution.failureCode == .childExit &&
            NativeLocalProviderKind(rawValue: execution.providerKind)?.isSubscription == true
        let interrupted = execution.status == .error && execution.failureCode == .providerOutputIncomplete ||
            execution.status == .interrupted || subscriptionChildExited
        offersContinue = interrupted && !separated.answer.isEmpty
        status = interrupted ? .interrupted : execution.status
        isTruncated = snapshot?.isTruncated ?? false
        failureCode = execution.failureCode
        failureDetails = execution.failureDiagnostic?.details
        isInherited = false; self.isRetryEligible = isRetryEligible
        providerText = Self.providerLabel(execution.providerKind)
        modelText = ChatAssistantExecutionPresentation.boundedModel(execution.modelID)
        failureDetail = execution.status == .error || execution.failureCode == .userStopped
            ? ChatSavedFailurePresentation.detail(for: execution.failureCode, diagnostic: execution.failureDiagnostic) : nil
    }

    init(context: NativeChatInheritedResponseContext) {
        let separated = NativeChatReasoningContent(context.content)
        content = separated.answer; reasoning = separated.reasoning
        status = context.status; isTruncated = context.isTruncated
        failureCode = nil
        failureDetails = nil
        offersContinue = context.status == .interrupted
        isInherited = true; isRetryEligible = false
        providerText = Self.providerLabel(context.providerKind)
        modelText = ChatAssistantExecutionPresentation.boundedModel(context.modelID)
        // Inherited context does not retain the original failure category.
        failureDetail = nil
    }

    private static func providerLabel(_ kind: String) -> String {
        switch NativeLocalProviderKind(rawValue: kind) {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .litellm: "LiteLLM"
        case .llamacpp: "llama.cpp"
        case .ollama: "Ollama"
        case .openai: "OpenAI"
        case .openrouter: "OpenRouter"
        case .anthropic: "Anthropic"
        case .custom, nil: "Custom provider"
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.content.utf8.elementsEqual(rhs.content.utf8) && lhs.reasoning == rhs.reasoning && lhs.status == rhs.status &&
            lhs.isTruncated == rhs.isTruncated && lhs.isInherited == rhs.isInherited &&
            lhs.isRetryEligible == rhs.isRetryEligible && lhs.providerText == rhs.providerText &&
            lhs.modelText.utf8.elementsEqual(rhs.modelText.utf8) && lhs.failureDetail == rhs.failureDetail &&
            lhs.failureCode == rhs.failureCode && lhs.failureDetails == rhs.failureDetails &&
            lhs.offersContinue == rhs.offersContinue
    }
}
