import CoreFoundation
import Foundation

/// Closed, payload-free rejection labels. Never interpolate vendor field names,
/// values, IDs, model names, prompt/reply content, paths, or account metadata.
enum NativeClaudeTextDiagnostic: String, Equatable, Sendable, CaseIterable {
    case initializeIdentity = "initialize-identity"
    case initializeCommands = "initialize-commands"
    case initializeModel = "initialize-model"
    case sessionIdentity = "session-identity"
    case sessionTools = "session-tools"
    case sessionMCP = "session-mcp"
    case sessionSlashCommands = "session-slash-commands"
    case sessionPermission = "session-permission"
    case sessionModel = "session-model"
    case responseModel = "response-model"
    case systemStatus = "system-status"
    case systemCompactBoundary = "system-compact-boundary"
    case systemHookStarted = "system-hook-started"
    case systemHookProgress = "system-hook-progress"
    case systemHookResponse = "system-hook-response"
    case systemFilesPersisted = "system-files-persisted"
    case systemTaskStarted = "system-task-started"
    case systemTaskProgress = "system-task-progress"
    case systemTaskNotification = "system-task-notification"
    case systemUnknown = "system-unknown"
    case systemThinkingTokens = "system-thinking-tokens"
    case contentBlockTool = "content-block-tool"
    case contentBlockServerTool = "content-block-server-tool"
    case contentBlockUnknown = "content-block-unknown"
    case contentDeltaToolInput = "content-delta-tool-input"
    case contentDeltaUnknown = "content-delta-unknown"
    case assistantTool = "assistant-tool"
    case assistantServerTool = "assistant-server-tool"
    case assistantUnknown = "assistant-unknown"
    case assistantParent = "assistant-parent"
    case assistantError = "assistant-error"
    case assistantErrorNull = "assistant-error-null"
    case assistantErrorString = "assistant-error-string"
    case assistantErrorObject = "assistant-error-object"
    case assistantErrorArray = "assistant-error-array"
    case assistantErrorBoolean = "assistant-error-boolean"
    case assistantErrorNumber = "assistant-error-number"
    case assistantReportedAuthenticationFailed = "assistant-error-reported-authentication-failed"
    case assistantReportedOauthOrgNotAllowed = "assistant-error-reported-oauth-org-not-allowed"
    case assistantReportedAccountOnHold = "assistant-error-reported-account-on-hold"
    case assistantReportedVerificationRequired = "assistant-error-reported-verification-required"
    case assistantReportedBillingError = "assistant-error-reported-billing-error"
    case assistantReportedRateLimit = "assistant-error-reported-rate-limit"
    case assistantReportedOverloaded = "assistant-error-reported-overloaded"
    case assistantReportedInvalidRequest = "assistant-error-reported-invalid-request"
    case assistantReportedModelNotFound = "assistant-error-reported-model-not-found"
    case assistantReportedServerError = "assistant-error-reported-server-error"
    case assistantReportedUnknown = "assistant-error-reported-unknown"
    case assistantReportedMaxOutputTokens = "assistant-error-reported-max-output-tokens"
    case assistantReportedCloudCredentialError = "assistant-error-reported-cloud-credential-error"
    case assistantMessage = "assistant-message"
    case assistantBeforeMessageStart = "assistant-before-message-start"
    case assistantIdentity = "assistant-identity"
    case assistantRole = "assistant-role"
    case assistantContentShape = "assistant-content-shape"
    case topRateLimit = "top-rate-limit"
    case topToolProgress = "top-tool-progress"
    case topToolSummary = "top-tool-summary"
    case topAuthStatus = "top-auth-status"
    case topPromptSuggestion = "top-prompt-suggestion"
    case topKeepAlive = "top-keep-alive"
    case topControlRequest = "top-control-request"
    case topUserEcho = "top-user-echo"
    case topUnknown = "top-unknown"

    static func loggableSystemSubtype(_ subtype: String) -> String {
        let words = subtype.split(separator: "_", omittingEmptySubsequences: false)
        guard subtype.utf8.count <= 32, (1...4).contains(words.count),
              !["sk", "token", "key", "auth", "cookie", "secret", "password", "bearer"].contains(String(words[0])),
              words.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 12 &&
                  $0.utf8.allSatisfy { (97...122).contains($0) } }) else { return "unavailable" }
        return subtype
    }

    static func system(subtype: String?) -> Self {
        switch subtype {
        case "compact_boundary": .systemCompactBoundary
        case "hook_started": .systemHookStarted
        case "hook_progress": .systemHookProgress
        case "hook_response": .systemHookResponse
        case "files_persisted": .systemFilesPersisted
        case "task_started": .systemTaskStarted
        case "task_progress": .systemTaskProgress
        case "task_notification": .systemTaskNotification
        default: .systemUnknown
        }
    }

    static func contentBlock(type: String?) -> Self {
        switch type {
        case "tool_use": .contentBlockTool
        case "server_tool_use": .contentBlockServerTool
        default: .contentBlockUnknown
        }
    }

    static func contentDelta(type: String?) -> Self {
        type == "input_json_delta" ? .contentDeltaToolInput : .contentDeltaUnknown
    }

    static func assistantErrorShape(_ value: Any, profile: NativeClaudeProtocolProfile) -> Self {
        if value is NSNull { return .assistantErrorNull }
        if let string = value as? String {
            // Public SDK 0.3.301 identifiers are descriptive reports only. They
            // do not establish cause or change admission, retry, or auth state.
            guard profile.isCandidate, string.utf8.allSatisfy({ $0 < 128 }) else {
                return .assistantErrorString
            }
            switch string {
            case "authentication_failed": return .assistantReportedAuthenticationFailed
            case "oauth_org_not_allowed": return .assistantReportedOauthOrgNotAllowed
            case "account_on_hold": return .assistantReportedAccountOnHold
            case "verification_required": return .assistantReportedVerificationRequired
            case "billing_error": return .assistantReportedBillingError
            case "rate_limit": return .assistantReportedRateLimit
            case "overloaded": return .assistantReportedOverloaded
            case "invalid_request": return .assistantReportedInvalidRequest
            case "model_not_found": return .assistantReportedModelNotFound
            case "server_error": return .assistantReportedServerError
            case "unknown": return .assistantReportedUnknown
            case "max_output_tokens": return .assistantReportedMaxOutputTokens
            case "cloud_credential_error": return .assistantReportedCloudCredentialError
            default: return .assistantErrorString
            }
        }
        if value is [String: Any] { return .assistantErrorObject }
        if value is [Any] { return .assistantErrorArray }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? .assistantErrorBoolean : .assistantErrorNumber
        }
        return .assistantError
    }

    static func assistantContent(types: [String?]) -> Self {
        if types.contains("tool_use") { return .assistantTool }
        if types.contains("server_tool_use") { return .assistantServerTool }
        return .assistantUnknown
    }

    static func topLevel(type: String) -> Self {
        switch type {
        case "rate_limit_event": .topRateLimit
        case "tool_progress": .topToolProgress
        case "tool_use_summary": .topToolSummary
        case "auth_status": .topAuthStatus
        case "prompt_suggestion": .topPromptSuggestion
        case "keep_alive": .topKeepAlive
        case "control_request": .topControlRequest
        case "user": .topUserEcho
        default: .topUnknown
        }
    }

    /// The closed `authentication_failed` label, in either form Fusion carries it:
    /// the real client's protocol rejection, or the fixed runtime code.
    static func isReportedAuthenticationFailure(_ error: Error) -> Bool {
        let runtime = (error as? NativeClaudeReportedAPIError)?.failure ?? (error as? NativeRuntimeError)
        return switch runtime {
        case .claudeTextProtocolRejected(.assistantReportedAuthenticationFailed)?: true
        case .runtimeFailure("claude-text-" + Self.assistantReportedAuthenticationFailed.rawValue, _, _)?: true
        default: false
        }
    }

    var message: String {
        switch self {
        case .assistantReportedAuthenticationFailed:
            "Claude reported an authentication failure [claude-text-\(rawValue)]. Check Claude Code in Models settings."
        case .assistantReportedModelNotFound:
            "Claude reported that this model was unavailable [claude-text-\(rawValue)]. Choose an available Claude model in the picker."
        case .assistantReportedRateLimit:
            "Claude reported a rate limit [claude-text-\(rawValue)]."
        default:
            "Fusion could not read Claude's response [claude-text-\(rawValue)]."
        }
    }
}
