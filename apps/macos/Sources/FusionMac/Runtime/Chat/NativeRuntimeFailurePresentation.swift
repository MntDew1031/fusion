import Foundation
import FusionCore

/// Child/provider text is deliberately not presentation authority. Only fixed
/// native wording for recognized diagnostic codes reaches the chat UI. The
/// generic fallback stays provider-neutral because these codes now cover
/// subscription providers as well as the local runtime.
enum NativeRuntimeFailurePresentation {
    static func savedDiagnostic(for error: Error, includeLocalNetworkEndpoint: Bool = true) -> NativeChatFailureDiagnostic? {
        guard let runtime = error as? NativeRuntimeError else { return nil }
        switch runtime {
        case .timedOut: return try? .init(category: .timeout)
        case .runtimeFailure(let code, _, let provider):
            if code == "provider-tool-invalid-streak" { return nil }
            let category: NativeChatFailureDiagnostic.Category = switch code {
            case "provider-output-budget-overrun": .invalidResponse
            case "provider-newest-input-too-large": .contextExceeded
            case "provider-model-memory-exceeded": .contextExceeded
            case "provider-tools-unsupported": .toolChoice
            default: .init(rawValue: code) ?? .unknown
            }
            return try? .init(category: category,
                httpStatus: provider?.httpStatus,
                transport: provider?.transportCode.flatMap(NativeChatFailureDiagnostic.Transport.init(rawValue:)),
                errorBodyType: provider?.errorBodyType.flatMap(NativeChatFailureDiagnostic.BodyType.init(rawValue:)),
                localNetworkEndpoint: includeLocalNetworkEndpoint &&
                    code == NativeChatFailureDiagnostic.Category.beforeRequest.rawValue
                    ? provider?.localNetworkEndpoint : nil)
        default: return nil
        }
    }

    static let invalidToolStreak = "Fusion stopped this turn after the model sent 3 invalid tool calls."
    static let genericFailure = "Fusion stopped this turn because the model request failed."
    static let timedOut = "Fusion stopped this turn because the model server took too long to respond."
    static let responseStorageLimit = "Fusion stopped this turn because it could not store a larger response."
    static let userStopped = "You stopped this reply."

    static let invalidToolArguments = "Fusion refused a tool call because its arguments were invalid. The tool did not run."

    static func message(code: String) -> String {
        let prefix = "codex-text-"
        if code.hasPrefix(prefix),
           let diagnostic = NativeCodexTextDiagnostic(rawValue: String(code.dropFirst(prefix.count))) {
            return diagnostic.message
        }
        return switch code {
        case "timeout":
            timedOut
        case "provider-authentication":
            "The model server refused authentication. Check the API key and model access in Models settings."
        case "provider-request-rejected":
            "The model server rejected the request. Check the selected model and its support for the requested tools or images."
        case "provider-model-memory-exceeded":
            "Ollama could not load the model at this context size because there is not enough memory. Try a smaller limit in Model limits."
        case "provider-context-exceeded":
            "The request exceeded this model's context window. Reduce the prompt or attached context, or increase the model's configured context limit."
        case "provider-newest-input-too-large":
            "Your newest message and attachments are too large for this model’s input budget. Shorten them and try again. Your chat history is kept."
        case "provider-model-unavailable":
            "The model or chat endpoint was not found. Check the model ID and server address in Models settings."
        case "provider-rate-limited":
            "The model server is busy or rate limited. Wait briefly and try again."
        case "provider-unavailable":
            "The model server returned a server error. Check the server and try again."
        case "provider-error-envelope":
            "The model server returned an error instead of a response stream. Check the model server and try again."
        case "provider-unreachable":
            "Fusion could not connect to the model server. Check the server address and network connection."
        case "provider-tailscale-disconnected":
            "Tailscale isn't connected. Turn on Tailscale on this Mac, then try again. Nothing was sent."
        case "provider-secure-connection":
            "The secure connection to the model server failed. Check its certificate and HTTPS configuration."
        case "provider-response-invalid":
            "The model server sent an invalid response. Check OpenAI-compatible streaming and tool calling on the server."
        case "browser-open-not-called":
            "The model did not open the requested page. Try again or open it yourself in the browser."
        case "provider-repeating-response":
            "The model repeated its reply. Fusion stopped the turn and kept the response so far."
        case "provider-empty-reply":
            "The model stopped without an answer or tool call. Retry or check that the server returns OpenAI-compatible chat content."
        case "provider-reasoning-only":
            "The model sent reasoning but no answer. Retry with a larger output limit or adjust the model’s thinking settings."
        case "provider-output-budget-overrun":
            "The model server sent an invalid response."
        case "response-event-buffer-overflow":
            "Fusion could not keep up with response updates and stopped this run. Any answer received so far is kept. Review recorded actions before trying again."
        case "provider-output-incomplete":
            "The model server reached its output limit. Continue this response or retry."
        case "provider-stream-disconnected":
            "Fusion stopped this turn after losing the connection to the model server. The unfinished answer was saved. Retry when the connection is available."
        case "provider-connection-failed-before-request":
            "Fusion could not connect to the model server before sending this request. Check the connection, then Retry."
        case "provider-output-budget-exhausted":
            "Fusion stopped further model calls because this task reached its output allowance. Review recorded actions before starting another turn."
        case "provider-critical-state-unverified":
            "Fusion could not verify critical tool states in this request and stopped the run. Review recorded actions before trying again."
        case "critical-state-witness-unsupported":
            "Update the matching local runtime before sending a request with critical tool states."
        case "tool-history-save-failed":
            "Fusion could not save tool history. This run stopped; a tool may already have changed files or browser content. Review the saved activity before trying again."
        case "provider-tool-schema-rejected":
            "The model server rejected the tool schemas. Check whether this model supports tools."
        case "provider-tool-choice-rejected":
            "The model server rejected the requested tool mode. Choose a model that supports tools."
        case "provider-tools-unsupported":
            "This server doesn't support tools. Turn on tool calling or use chat only."
        case "tool-call-invalid":
            "The model returned an invalid or incomplete tool request. Check tool-calling support for the selected model and try again."
        case "tool-call-arguments-invalid":
            invalidToolArguments
        case "provider-tool-invalid-streak":
            invalidToolStreak
        case "workspace-call-budget-exhausted":
            "The model used all \(NativeWorkspaceToolLimits.maximumCalls) permitted workspace actions. Review recorded activity, then resume the Local Worker task."
        case "claude-workspace-account-rejected":
            "Claude reported an account or authentication rejection [claude-workspace-account-rejected]. Any answer received so far is kept. Review recorded actions before trying again."
        case "claude-workspace-rate-limited":
            "Claude reported a rate limit [claude-workspace-rate-limited]. Any answer received so far is kept. Review recorded actions before trying again."
        case "claude-workspace-provider-error":
            "Claude reported an API error and could not complete this response [claude-workspace-provider-error]. Any answer received so far is kept. Review recorded actions before trying again."
        case "codex-text-process-exit":
            "Codex stopped before finishing this response [codex-text-process-exit]. Any answer received so far is kept. Check the connection in Models settings before trying again."
        case "codex-text-reply-failed":
            "Codex could not complete this reply. Any answer received so far is kept. Check the selected model and subscription usage in Models settings, then retry."
        case "codex-text-model-unavailable":
            "This Codex model is no longer available. Choose a model from the current subscription catalog."
        case "claude-text-assistant-error-reported-authentication-failed":
            NativeClaudeTextDiagnostic.assistantReportedAuthenticationFailed.message
        case "claude-text-assistant-error-reported-model-not-found":
            NativeClaudeTextDiagnostic.assistantReportedModelNotFound.message
        case "codex-text-signed-out":
            "Codex reported that you are signed out or your session expired [codex-text-signed-out]. Sign in again in Models settings, then retry."
        case "codex-text-usage-limit":
            "Codex reported that your subscription usage limit was reached [codex-text-usage-limit]. Any answer received so far is kept. Check your usage in Models settings, then try again later."
        case "codex-text-connection-dropped":
            "Codex lost its connection before finishing this response [codex-text-connection-dropped]. Any answer received so far is kept. Check your network connection, then retry."
        case "claude-text-assistant-error-reported-rate-limit":
            NativeClaudeTextDiagnostic.assistantReportedRateLimit.message
        // Claude subscription text turns. Each closed code names its failure
        // class and carries the exact bracketed code for diagnosis. None repeats
        // vendor text, and none asserts a cause Fusion did not determine.
        case "claude-text-process-exit":
            "Claude Code stopped before finishing this response [claude-text-process-exit]. Any answer received so far is kept; try again."
        case "claude-text-trailing-frame":
            "Claude Code ended with an incomplete response frame [claude-text-trailing-frame]. Any answer received so far is kept; try again."
        case "claude-text-missing-result":
            "Claude Code ended without a final result for this response [claude-text-missing-result]. Any answer received so far is kept; try again."
        case "claude-text-result-state":
            "Claude did not provide a verifiable complete response [claude-text-result-state]. The unfinished answer is kept; try again."
        case "claude-text-provider-result":
            "Claude Code did not provide a verifiable successful result for this request [claude-text-provider-result]. The unfinished answer is kept; try again."
        case "claude-text-mirror-shape":
            "Claude's verification copy could not be matched to this streamed response [claude-text-mirror-shape]. The unfinished answer is kept; try again."
        case "claude-text-mirror-mismatch":
            "Response verification failed: Claude's verification copy did not match the streamed answer [claude-text-mirror-mismatch]. The unfinished answer is kept."
        case "claude-text-result-mismatch":
            "Response verification failed: Claude's final result could not be verified against the streamed answer [claude-text-result-mismatch]. The unfinished answer is kept."
        default:
            genericFailure
        }
    }
}


// Only these fixed provider labels may cross into the UI or system log.
struct NativeProviderFailureDetails: Equatable, Sendable {
    private static let allowedCodes: Set<String> = [
        "context_length_exceeded", "context_window_exceeded", "max_context_length_exceeded",
        "prompt_too_long", "input_too_long", "ContextWindowExceededError", "authentication_error",
        "invalid_request_error", "rate_limit_exceeded", "model_not_found", "internal_server_error", "server_error",
    ]

    private static let allowedTransportCodes: Set<String> = ["ECONNREFUSED", "ECONNRESET", "ENETUNREACH", "ENETDOWN", "EHOSTUNREACH", "EHOSTDOWN", "EADDRNOTAVAIL", "ENOTFOUND", "EAI_AGAIN", "ETIMEDOUT", "EACCES", "EPERM", "UND_ERR_CONNECT_TIMEOUT", "UND_ERR_SOCKET"]
    let providerOutputObserved: Bool?
    let errorBodyType: String?
    let transportCode: String?
    let localNetworkEndpoint: Bool?
    let httpStatus: Int?
    let providerCode: String?
    let retryAfterSeconds: Int?
    let resetAtUnixSeconds: Int64?
    private let reasoningTokens: Int?
    private let reasoningTokensEstimated: Bool

    init(httpStatus: Int?, providerCode: String?, retryAfterSeconds: Int? = nil, resetAtUnixSeconds: Int64? = nil,
         providerOutputObserved: Bool? = nil, errorBodyType: String? = nil, transportCode: String? = nil,
         localNetworkEndpoint: Bool? = nil) throws {
        guard httpStatus != nil || providerCode != nil || providerOutputObserved != nil || transportCode != nil,
              errorBodyType.map({ httpStatus != nil && ["empty", "json", "html", "text"].contains($0) }) != false,
              transportCode.map({ Self.allowedTransportCodes.contains($0) }) != false,
              httpStatus.map({ (400...599).contains($0) }) != false,
              retryAfterSeconds.map({ httpStatus == 429 && (0...86_400).contains($0) }) != false,
              resetAtUnixSeconds.map({ providerCode == "rate_limit_exceeded" && httpStatus == nil &&
                  (1...4_102_444_800).contains($0) }) != false,
              providerCode.map({ Self.allowedCodes.contains($0) || httpStatus.map(String.init) == $0 }) != false,
              localNetworkEndpoint == nil || (localNetworkEndpoint == true && providerOutputObserved == false &&
                  httpStatus == nil && providerCode == nil && errorBodyType == nil &&
                  transportCode.map { ["EHOSTUNREACH", "ENETUNREACH", "EADDRNOTAVAIL"].contains($0) } == true)
        else { throw NativeRuntimeError.malformedResponse }
        self.providerOutputObserved = providerOutputObserved
        self.errorBodyType = errorBodyType
        self.transportCode = transportCode
        self.localNetworkEndpoint = localNetworkEndpoint
        self.httpStatus = httpStatus
        self.providerCode = providerCode
        self.retryAfterSeconds = retryAfterSeconds
        self.resetAtUnixSeconds = resetAtUnixSeconds
        reasoningTokens = nil
        reasoningTokensEstimated = false
    }

    init(reasoningTokens: Int, estimated: Bool, providerOutputObserved: Bool? = nil) throws {
        guard providerOutputObserved != false, (1...65_536).contains(reasoningTokens) else { throw NativeRuntimeError.malformedResponse }
        self.providerOutputObserved = providerOutputObserved
        errorBodyType = nil
        transportCode = nil
        localNetworkEndpoint = nil
        httpStatus = nil
        providerCode = nil
        retryAfterSeconds = nil
        resetAtUnixSeconds = nil
        self.reasoningTokens = reasoningTokens
        reasoningTokensEstimated = estimated
    }

    var notice: String {
        if let reasoningTokens {
            return " Stopped after \(reasoningTokensEstimated ? "about " : "")\(reasoningTokens) reasoning tokens."
        }
        let parts = [httpStatus.map { "HTTP \($0)" }, providerCode.map { "provider code \($0)" },
            transportCode.map { "connection \($0)" }, errorBodyType.map { "error body: \($0)" },
            providerOutputObserved.map { $0 ? "response activity received" : "no response activity received" }].compactMap { $0 }
        let delay = retryAfterSeconds.map { " The server asks you to retry after \($0) \($0 == 1 ? "second" : "seconds")." } ?? ""
        let reset = resetAtUnixSeconds.map {
            " Last reported reset: \(Date(timeIntervalSince1970: TimeInterval($0)).ISO8601Format())."
        } ?? ""
        return " (\(parts.joined(separator: ", ")))." + delay + reset
    }
}


/// Shared M85 context-limit error wording used identically in both the chat
/// terminal failure row and the banner above the message box.
enum NativeContextLimitErrorPresentation {
    static let contextErrorCodes: Set<String> = [
        "provider-context-exceeded",
        "provider-newest-input-too-large",
        "provider-model-memory-exceeded",
    ]

    static func isMemoryError(_ error: Error) -> Bool {
        guard case .runtimeFailure(let code, _, _)? = error as? NativeRuntimeError else { return false }
        return code == "provider-model-memory-exceeded"
    }

    static func suggestedSmallerLimit(for requestedTokens: Int) -> Int {
        for step in [65_536, 32_768, 16_384, 8_192, 4_096] where requestedTokens > step {
            return step
        }
        return max(1_024, requestedTokens / 2)
    }

    static func memoryFailureMessage(model: String, requestedTokens: Int?) -> String {
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "this model" : model
        if let requestedTokens, requestedTokens > 0 {
            let smaller = suggestedSmallerLimit(for: requestedTokens)
            return "Ollama could not load \(modelName) with a \(requestedTokens.formatted())-token context window because there is not enough memory. Try a smaller limit such as \(smaller.formatted()) in Model limits."
        }
        return "Ollama could not load \(modelName) at this context size because there is not enough memory. Try a smaller limit in Model limits."
    }

    static func isContextLimitError(_ error: Error) -> Bool {
        guard case .runtimeFailure(let code, _, _)? = error as? NativeRuntimeError else { return false }
        return contextErrorCodes.contains(code)
    }

    static func sourceLabel(for provenance: NativeModelContextCapacityProvenance) -> String {
        switch provenance {
        case .manual: return "set by you"
        case .advertised: return "reported by server"
        case .fallback: return "automatic default"
        }
    }

    static func estimatedNeededTokens(request: NativeRuntimeGenerateRequest) -> Int {
        var bytes = request.prompt.utf8.count
        for msg in request.history {
            bytes += msg.content.utf8.count
        }
        return max(1, (bytes + 3) / 4)
    }

    static func message(
        model: String,
        neededTokens: Int?,
        allowedTokens: Int?,
        provenance: NativeModelContextCapacityProvenance?
    ) -> String {
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "this model" : model
        if let neededTokens, let allowedTokens, let provenance {
            return "This message needs about \(neededTokens.formatted()) tokens. The limit for \(modelName) is \(allowedTokens.formatted()) (\(sourceLabel(for: provenance)))."
        }
        if let allowedTokens, let provenance {
            return "This message is too large for \(modelName). The limit for \(modelName) is \(allowedTokens.formatted()) (\(sourceLabel(for: provenance)))."
        }
        return "This message is too large for \(modelName)'s context window. Open model limits to raise it."
    }

    static func message(
        for request: NativeRuntimeGenerateRequest,
        engineEstimatedInputTokens: Int? = nil,
        error: Error? = nil
    ) -> String {
        let policy = request.contextPolicy
        if case .runtimeFailure("provider-context-exceeded", _, let provider)? = error as? NativeRuntimeError,
           provider?.httpStatus != nil || provider?.providerCode != nil {
            if let estimate = engineEstimatedInputTokens, let policy, estimate > policy.capacityTokens {
                return message(model: request.provider.modelId, neededTokens: estimate,
                    allowedTokens: policy.capacityTokens, provenance: policy.capacityProvenance)
            }
            return serverRefusalMessage(model: request.provider.modelId, estimate: engineEstimatedInputTokens, policy: policy)
        }
        return message(
            model: request.provider.modelId,
            neededTokens: engineEstimatedInputTokens ?? estimatedNeededTokens(request: request),
            allowedTokens: policy?.capacityTokens,
            provenance: policy?.capacityProvenance
        )
    }

    private static func serverRefusalMessage(model: String, estimate: Int?, policy: NativeRuntimeContextPolicy?) -> String {
        var detail = "The model server rejected the context for \(model)."
        if let policy {
            let count = estimate.map { "estimated \($0.formatted()) input tokens and used" } ?? "used"
            detail += " Fusion \(count) a limit of \(policy.capacityTokens.formatted()) tokens (\(sourceLabel(for: policy.capacityProvenance)))."
        }
        return detail + " Check the model’s context limit on the server."
    }
}
