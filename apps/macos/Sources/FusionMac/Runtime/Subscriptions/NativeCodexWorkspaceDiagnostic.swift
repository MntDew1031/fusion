import CoreFoundation
import Foundation
import OSLog

/// Workspace diagnostics expose only fixed labels and bounded counts. Never log
/// vendor frames, prompts, replies, tool arguments, paths, identities, accounts,
/// arbitrary error descriptions, or credentials.
enum NativeCodexWorkspaceDiagnostic {
    enum Stage: String, Equatable, Sendable {
        case run, preflight, launch, initialize, admission
        case threadStart = "thread-start"
        case threadValidation = "thread-validation"
        case turnStart = "turn-start"
        case turnValidation = "turn-validation"
        case sessionStart = "session-start"
        case pendingDispatch = "pending-dispatch"
        case terminalWait = "terminal-wait"
        case ingress, ingressReserve = "ingress-reserve", ingressBuffer = "ingress-buffer"
        case dispatch, toolReserve = "tool-reserve", eventReceive = "event-receive"
        case deltaDelivery = "delta-delivery", toolSubmit = "tool-submit"
        case unsubscribe, finish, processEnd = "process-end", timeout, cancel
    }

    enum Code: String, Equatable, Sendable {
        case toolIdentity = "tool-identity"
        case toolJSON = "tool-json"
        case toolUnsupported = "tool-unsupported"
        case toolStale = "tool-stale"
        case toolBusy = "tool-busy"
        case toolReplay = "tool-replay"
        case toolLimit = "tool-limit"
        case toolResult = "tool-result"
        case toolPhase = "tool-phase"
        case toolTerminal = "tool-terminal"
        case toolTransfer = "tool-transfer"
        case transportVersion = "transport-version"
        case transportCapability = "transport-capability"
        case transportAccountDisabled = "transport-account-disabled"
        case transportRequest = "transport-request"
        case transportFrame = "transport-frame"
        case transportOversized = "transport-oversized"
        case transportOutput = "transport-output"
        case transportUnexpected = "transport-unexpected"
        case transportBusy = "transport-busy"
        case transportNotStarted = "transport-not-started"
        case transportLaunch = "transport-launch"
        case transportWrite = "transport-write"
        case transportTimeout = "transport-timeout"
        case transportCancelled = "transport-cancelled"
        case transportChildExited = "transport-child-exited"
        case transportRemote = "transport-remote"
        case transportSessionExhausted = "transport-session-exhausted"
        case transportTextProtocol = "transport-text-protocol"
        case cancelled, other
    }

    enum Capability: String, Equatable, Sendable {
        case reads
        case reviewedMutations = "reviewed-mutations"
        case reviewedCommands = "reviewed-commands"
    }

    enum EventItem: String, Equatable, Sendable {
        case userMessage = "user-message", reasoning, agentMessage = "agent-message"
        case dynamicToolCall = "dynamic-tool-call", contextCompaction = "context-compaction"
        case missing, unknown
    }

    struct EventShape: Equatable, Sendable {
        let method: String
        let item: EventItem
    }

    // Exact ServerNotification names from the pinned 0.149.1 generated schema.
    private static let protocolMethods: Set<String> = [
        "error", "thread/started", "thread/status/changed", "thread/archived", "thread/deleted",
        "thread/unarchived", "thread/closed", "thread/reverted", "skills/changed", "thread/name/updated",
        "thread/goal/updated", "thread/goal/cleared", "thread/queue/changed", "project/changed",
        "thread/project/updated", "thread/environment/connected", "thread/environment/disconnected",
        "thread/settings/updated", "thread/tokenUsage/updated", "turn/started", "hook/started",
        "turn/completed", "hook/completed", "turn/diff/updated", "turn/plan/updated", "item/started",
        "item/autoApprovalReview/started", "item/autoApprovalReview/completed",
        "autoApprovalReview/strictReviewRequired", "item/completed", "item/agentMessage/delta",
        "item/plan/delta", "command/exec/outputDelta", "process/outputDelta", "process/exited",
        "item/commandExecution/outputDelta", "item/commandExecution/terminalInteraction",
        "item/fileChange/outputDelta", "item/fileChange/patchUpdated", "serverRequest/resolved",
        "item/mcpToolCall/progress", "mcpServer/oauthLogin/completed", "mcpServer/startupStatus/updated",
        "account/updated", "account/rateLimits/updated", "app/list/updated", "remoteControl/status/changed",
        "externalAgentConfig/import/progress", "externalAgentConfig/import/completed", "fs/changed",
        "item/reasoning/summaryTextDelta", "item/reasoning/summaryPartAdded", "item/reasoning/textDelta",
        "thread/compacted", "model/rerouted", "model/verification", "turn/moderationMetadata",
        "model/safetyBuffering/updated", "warning", "guardianWarning", "deprecationNotice", "configWarning",
        "fuzzyFileSearch/sessionUpdated", "fuzzyFileSearch/sessionCompleted", "thread/realtime/started",
        "thread/realtime/itemAdded", "thread/realtime/transcript/delta", "thread/realtime/transcript/done",
        "thread/realtime/outputAudio/delta", "thread/realtime/sdp", "thread/realtime/error",
        "thread/realtime/closed", "windows/worldWritableWarning", "windowsSandbox/setupCompleted",
        "account/login/completed"
    ]

    private static let errorLabels: Set<String> = [
        "contextWindowExceeded", "sessionBudgetExceeded", "usageLimitExceeded", "serverOverloaded",
        "cyberPolicy", "misalignmentPolicyViolation", "internalServerError", "unauthorized", "badRequest",
        "threadRollbackFailed", "sandboxError", "other"
    ]

    private static let errorObjectLabels: Set<String> = [
        "httpConnectionFailed", "responseStreamConnectionFailed", "responseStreamDisconnected",
        "responseTooManyFailedAttempts", "activeTurnNotSteerable"
    ]

    struct Admission: Equatable, Sendable {
        let capability: Capability
        let configuredReads: Int
        let configuredMutations: Int
        let configuredCommands: Int
        let admittedReads: Int
        let admittedMutations: Int
        let admittedCommands: Int
    }

    struct Terminal: Equatable, Sendable {
        let calls: Int
        let compactions: Int
    }

    static func code(for error: Error) -> Code {
        if let error = error as? NativeSubscriptionToolError {
            return switch error {
            case .invalidIdentity: .toolIdentity
            case .invalidJSON: .toolJSON
            case .unsupported: .toolUnsupported
            case .stale: .toolStale
            case .busy: .toolBusy
            case .replay: .toolReplay
            case .limit: .toolLimit
            case .invalidResult: .toolResult
            case .invalidPhase: .toolPhase
            case .terminal: .toolTerminal
            case .transfer: .toolTransfer
            }
        }
        if let error = error as? NativeCodexTransportError {
            return switch error {
            case .unsupportedVersion: .transportVersion
            case .capabilityNotAdmitted: .transportCapability
            case .accountOperationsDisabled: .transportAccountDisabled
            case .invalidRequest: .transportRequest
            case .malformedFrame: .transportFrame
            case .oversizedFrame: .transportOversized
            case .outputLimit: .transportOutput
            case .unexpectedResponse: .transportUnexpected
            case .busy: .transportBusy
            case .notStarted: .transportNotStarted
            case .launchFailed: .transportLaunch
            case .writeFailed: .transportWrite
            case .timedOut: .transportTimeout
            case .cancelled: .transportCancelled
            case .childExited: .transportChildExited
            // The workspace route keeps one remote-failure label for every reported turn failure.
            case .remoteFailure, .signedOut, .usageLimit, .connectionDropped, .modelUnavailable: .transportRemote
            case .sessionExhausted: .transportSessionExhausted
            case .textProtocolRejected(_): .transportTextProtocol
            }
        }
        return error is CancellationError ? .cancelled : .other
    }

    static func admission(configuration: NativeWorkspaceConfiguration,
                          catalog: NativeSubscriptionToolCatalog) -> Admission {
        Admission(
            capability: label(for: catalog.capability),
            configuredReads: count(NativeSubscriptionToolCatalog.readNames, in: configuration.tools),
            configuredMutations: count(NativeSubscriptionToolCatalog.mutationNames, in: configuration.tools),
            configuredCommands: count(NativeSubscriptionToolCatalog.commandNames, in: configuration.tools),
            admittedReads: count(NativeSubscriptionToolCatalog.readNames, in: catalog.names),
            admittedMutations: count(NativeSubscriptionToolCatalog.mutationNames, in: catalog.names),
            admittedCommands: count(NativeSubscriptionToolCatalog.commandNames, in: catalog.names)
        )
    }

    /// Reads only allowlisted method and item-type values.
    static func eventShape(_ frame: Data) -> EventShape { eventShape(eventObject(frame)) }

    private static func eventShape(_ object: [String: Any]) -> EventShape {
        let method = protocolMethod(object["method"] as? String ?? "")
        guard method == "item/started" || method == "item/completed",
              let params = object["params"] as? [String: Any],
              let item = params["item"] as? [String: Any],
              let rawType = item["type"] as? String else {
            return .init(method: method, item: .missing)
        }
        let itemType: EventItem = switch rawType {
        case "userMessage": .userMessage
        case "reasoning": .reasoning
        case "agentMessage": .agentMessage
        case "dynamicToolCall": .dynamicToolCall
        case "contextCompaction": .contextCompaction
        default: .unknown
        }
        return .init(method: method, item: itemType)
    }

    private static func eventObject(_ frame: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any] ?? [:]
    }

    private static func protocolMethod(_ raw: String) -> String {
        protocolMethods.first { $0.utf8.elementsEqual(raw.utf8) } ?? "unknown"
    }

    static func providerErrorCode(_ failure: [String: Any]?) -> String {
        guard let failure, NativeCodexTextSession.reportedFailure(failure) != nil else {
            return Code.transportRemote.rawValue
        }
        if let raw = failure["codexErrorInfo"] as? String,
           let label = errorLabels.first(where: { $0.utf8.elementsEqual(raw.utf8) }) {
            return label
        }
        let fallback = Code.transportRemote.rawValue
        guard let object = failure["codexErrorInfo"] as? [String: Any], object.count == 1,
              let entry = object.first,
              let key = errorObjectLabels.first(where: { $0.utf8.elementsEqual(entry.key.utf8) }),
              let fields = entry.value as? [String: Any] else { return fallback }
        if key == "activeTurnNotSteerable" {
            guard let kind = fields["turnKind"] as? String, kind == "review" || kind == "compact" else {
                return fallback
            }
        } else if let rawStatus = fields["httpStatusCode"], !(rawStatus is NSNull) {
            guard let status = rawStatus as? NSNumber, CFGetTypeID(status) != CFBooleanGetTypeID(),
                  UInt16(exactly: status.doubleValue) != nil else { return fallback }
        }
        return key
    }

    static func record(_ error: Error, at stage: Stage) {
        let code = code(for: error)
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "CodexWorkspace")
            .error("Codex workspace failure stage=\(stage.rawValue, privacy: .public) code=\(code.rawValue, privacy: .public)")
    }

    static func recordEventRejection(_ error: Error, frame: Data) {
        let object = eventObject(frame)
        let shape = eventShape(object)
        let code = code(for: error)
        let params = object["params"] as? [String: Any]
        let turn = params?["turn"] as? [String: Any]
        let label = code == .transportRemote && (shape.method == "error" || shape.method == "turn/completed")
            ? providerErrorCode((shape.method == "error" ? params?["error"] : turn?["error"]) as? [String: Any])
            : code.rawValue
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "CodexWorkspace")
            .error("Codex workspace failure stage=event-receive code=\(label, privacy: .public) method=\(shape.method, privacy: .public) item=\(shape.item.rawValue, privacy: .public)")
    }

    static func recordIgnoredNotification(_ method: String) {
        let label = protocolMethod(method)
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "CodexWorkspace")
            .notice("Codex workspace ignored notification stage=event-receive method=\(label, privacy: .public)")
    }

    static func recordRetry(_ failure: [String: Any]) {
        let code = providerErrorCode(failure)
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "CodexWorkspace")
            .notice("Codex workspace retry stage=event-receive code=\(code, privacy: .public) method=error")
    }

    static func recordAdmission(_ value: Admission) {
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "CodexWorkspace")
            .info("Codex workspace admission capability=\(value.capability.rawValue, privacy: .public) configuredReads=\(value.configuredReads) configuredMutations=\(value.configuredMutations) configuredCommands=\(value.configuredCommands) admittedReads=\(value.admittedReads) admittedMutations=\(value.admittedMutations) admittedCommands=\(value.admittedCommands)")
    }

    static func recordTerminal(_ value: Terminal) {
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "CodexWorkspace")
            .info("Codex workspace terminal calls=\(value.calls) compactions=\(value.compactions)")
    }

    private static func label(for capability: NativeSubscriptionWorkspaceCapability) -> Capability {
        switch capability {
        case .reads: .reads
        case .reviewedMutations: .reviewedMutations
        case .reviewedCommands: .reviewedCommands
        }
    }

    private static func count(_ fixedNames: [String], in admittedNames: [String]) -> Int {
        fixedNames.reduce(into: 0) { result, name in
            if admittedNames.contains(name) { result += 1 }
        }
    }
}
