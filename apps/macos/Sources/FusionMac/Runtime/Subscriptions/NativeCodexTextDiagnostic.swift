import Foundation

/// Closed, payload-free rejection labels. Never interpolate vendor method strings,
/// IDs, error messages, prompt/reply content, URLs, or account metadata.
enum NativeCodexTextDiagnostic: String, Equatable, Sendable, CaseIterable {
    case frame = "frame"
    case responseIdentity = "response-identity"
    case threadShape = "thread-shape"
    case threadEphemeral = "thread-ephemeral"
    case threadModel = "thread-model"
    case threadApproval = "thread-approval"
    case threadRoots = "thread-roots"
    case threadSandbox = "thread-sandbox"
    case threadIdentity = "thread-identity"
    case turnResponse = "turn-response"
    case remoteControl = "remote-control"
    case accountEvent = "account-event"
    case postTerminal = "post-terminal"
    case rateLimits = "rate-limits"
    case threadStarted = "thread-started"
    case threadStatus = "thread-status"
    case threadSettings = "thread-settings"
    case turnStarted = "turn-started"
    case turnCompleted = "turn-completed"
    case tokenUsage = "token-usage"
    case messageDelta = "message-delta"
    case itemStarted = "item-started"
    case itemCompleted = "item-completed"
    case reasoning = "reasoning"
    case warning = "warning"
    case error = "error"
    case modelRerouted = "model-rerouted"
    case modelVerification = "model-verification"
    case turnModerationMetadata = "turn-moderation-metadata"
    case modelSafetyBuffering = "model-safety-buffering"
    case unknownNotification = "unknown-notification"

    static func notification(_ method: String) -> Self {
        switch method {
        case "remoteControl/status/changed": .remoteControl
        case "account/updated", "account/login/completed": .accountEvent
        case "account/rateLimits/updated": .rateLimits
        case "thread/started": .threadStarted
        case "thread/status/changed": .threadStatus
        case "thread/settings/updated": .threadSettings
        case "turn/started": .turnStarted
        case "turn/completed": .turnCompleted
        case "thread/tokenUsage/updated": .tokenUsage
        case "item/agentMessage/delta": .messageDelta
        case "item/started": .itemStarted
        case "item/completed": .itemCompleted
        case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta", "item/reasoning/summaryPartAdded": .reasoning
        case "warning": .warning
        case "error": .error
        case "model/rerouted": .modelRerouted
        case "model/verification": .modelVerification
        case "turn/moderationMetadata": .turnModerationMetadata
        case "model/safetyBuffering/updated": .modelSafetyBuffering
        default: .unknownNotification
        }
    }

    static func decorate(_ error: NativeCodexTransportError, at point: Self) -> NativeCodexTransportError {
        switch error {
        case .malformedFrame, .unexpectedResponse: .textProtocolRejected(point)
        default: error // Preserve cancellation, limits, capability denial and existing precise labels.
        }
    }

    var message: String {
        "Codex protocol check rejected [codex-text-\(rawValue)]. Reconnect in Models settings before retrying."
    }
}
