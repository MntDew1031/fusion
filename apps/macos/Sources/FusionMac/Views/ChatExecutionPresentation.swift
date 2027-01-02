import Foundation
import FusionCore

struct ChatExecutionElapsedPresentation: Equatable, Sendable {
    let displayText: String
    let accessibilityText: String

    init(startedAtMilliseconds: Int64, completedAtMilliseconds: Int64) {
        let elapsed = max(0, completedAtMilliseconds - startedAtMilliseconds)
        switch elapsed {
        case ..<1_000:
            displayText = "<1s"
            accessibilityText = "under 1 second"
        case ..<60_000:
            let seconds = elapsed / 1_000
            displayText = "\(seconds)s"
            accessibilityText = Self.plural(seconds, unit: "second")
        case ..<3_600_000:
            let minutes = elapsed / 60_000
            let seconds = elapsed / 1_000 % 60
            displayText = seconds == 0 ? "\(minutes)m" : "\(minutes)m \(seconds)s"
            accessibilityText = [
                Self.plural(minutes, unit: "minute"),
                seconds == 0 ? nil : Self.plural(seconds, unit: "second"),
            ].compactMap { $0 }.joined(separator: " ")
        case ..<360_000_000:
            let hours = elapsed / 3_600_000
            let minutes = elapsed / 60_000 % 60
            displayText = minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
            accessibilityText = [
                Self.plural(hours, unit: "hour"),
                minutes == 0 ? nil : Self.plural(minutes, unit: "minute"),
            ].compactMap { $0 }.joined(separator: " ")
        default:
            displayText = "100h+"
            accessibilityText = "at least 100 hours"
        }
    }

    private static func plural(_ value: Int64, unit: String) -> String {
        "\(value) \(unit)\(value == 1 ? "" : "s")"
    }
}

struct ChatAssistantExecutionPresentation: Equatable, Sendable {
    static let maximumModelPresentationBytes = 64

    let modelText: String
    let totalTokensText: String?
    let elapsed: ChatExecutionElapsedPresentation
    let executionID: String
    let browserSources: [ChatMarkdownDocument.Source]

    var displayText: String {
        [modelText, totalTokensText, elapsed.displayText].compactMap { $0 }.joined(separator: " · ")
    }

    var accessibilityLabel: String {
        let tokenDescription = totalTokensText.map { "\($0) total" }
        return ["Response details", "Model \(modelText)", tokenDescription, "Elapsed \(elapsed.accessibilityText)"]
            .compactMap { $0 }
            .joined(separator: ". ") + "."
    }

    init?(execution: NativeChatExecutionRecord, toolRecords: [NativeChatToolRecord] = []) {
        guard execution.status == .complete,
              let completedAtMilliseconds = execution.completedAtMilliseconds else { return nil }
        executionID = execution.executionID
        modelText = Self.boundedModel(execution.modelID)
        totalTokensText = execution.tokenUsage?.totalTokens.map {
            "\(Self.groupedDecimal($0)) \($0 == 1 ? "token" : "tokens")"
        }
        elapsed = ChatExecutionElapsedPresentation(
            startedAtMilliseconds: execution.startedAtMilliseconds,
            completedAtMilliseconds: completedAtMilliseconds
        )
        browserSources = Self.observedBrowserSources(executionID: execution.executionID, records: toolRecords)
    }

    static func observedBrowserSources(executionID: String, records: [NativeChatToolRecord]) -> [ChatMarkdownDocument.Source] {
        struct SnapshotSource: Decodable {
            let origin: String
            let url: String
            let title: String
        }
        var seen: Set<URL> = []
        var sources: [ChatMarkdownDocument.Source] = []
        for record in records where record.executionID == executionID && record.toolName == "browser_snapshot" &&
            record.delivery == .delivered && record.outcome?.status == .completed {
            guard let output = record.outcome?.output, !output.isTruncated, !output.sourceTruncated,
                  let snapshot = try? JSONDecoder().decode(SnapshotSource.self, from: Data(output.excerpt.utf8)),
                  snapshot.url.utf8.count <= 4_096, let url = URL(string: snapshot.url),
                  NativeBrowserAuthority.origin(of: url) == snapshot.origin,
                  seen.insert(url).inserted else { continue }
            let title = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let safeTitle = !title.isEmpty && title.utf8.count <= 1_024 && !title.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
            }
            sources.append(.init(title: safeTitle ? title : (url.host ?? "Browser page"), url: url))
            if sources.count == 12 { break }
        }
        return sources
    }

    private static func groupedDecimal(_ value: UInt64) -> String {
        let digits = String(value)
        guard digits.count > 3 else { return digits }
        var groups: [Substring] = []
        var end = digits.endIndex
        while end > digits.startIndex {
            let start = digits.index(end, offsetBy: -3, limitedBy: digits.startIndex) ?? digits.startIndex
            groups.append(digits[start..<end])
            end = start
        }
        return groups.reversed().joined(separator: ",")
    }

    static func boundedModel(_ value: String) -> String {
        guard value.utf8.count > maximumModelPresentationBytes else { return value }
        let ellipsis = "…"
        let availableBytes = maximumModelPresentationBytes - ellipsis.utf8.count
        let prefixBudget = availableBytes * 2 / 3
        let suffixBudget = availableBytes - prefixBudget

        var prefix: [Character] = [], prefixBytes = 0
        for character in value {
            let bytes = String(character).utf8.count
            guard prefixBytes + bytes <= prefixBudget else { break }
            prefix.append(character)
            prefixBytes += bytes
        }

        var reversedSuffix: [Character] = [], suffixBytes = 0
        for character in value.reversed() {
            let bytes = String(character).utf8.count
            guard suffixBytes + bytes <= suffixBudget else { break }
            reversedSuffix.append(character)
            suffixBytes += bytes
        }
        return String(prefix) + ellipsis + String(reversedSuffix.reversed())
    }
}

/// Bounded, display-only explanations of the category saved with a response.
/// Never reconstruct a more specific transient error from a coarse failure code.
enum ChatSavedFailurePresentation {
    static let stoppedBeforeFinishing = "Fusion stopped this turn before it received a complete reply. Try again."

    static func detail(for code: NativeChatExecutionFailureCode?,
                       diagnostic: NativeChatFailureDiagnostic? = nil) -> String? {
        if let diagnostic, diagnostic.category != .unknown,
           code == .providerFailure || code == .providerFailedWithoutOutput {
            return NativeRuntimeFailurePresentation.message(code: diagnostic.category.rawValue)
        }
        return switch code {
        case .timeout: NativeRuntimeFailurePresentation.timedOut
        case .runtimeUnavailable: "Fusion could not start the turn because the model connection was unavailable or busy."
        case .launchFailure: "Fusion could not start the model connection."
        case .writeFailure: "Fusion could not send the request to the model."
        case .authenticationFailure: "Fusion could not authenticate the model connection."
        case .protocolFailure: "Fusion could not process this request or response."
        case .responseFailure: stoppedBeforeFinishing
        case .outputLimit: NativeRuntimeFailurePresentation.responseStorageLimit
        case .providerOutputIncomplete: NativeRuntimeFailurePresentation.message(code: "provider-output-incomplete")
        case .providerStreamDisconnected: NativeRuntimeFailurePresentation.message(code: "provider-stream-disconnected")
        case .providerConnectionFailedBeforeRequest: "The request was not sent. Check the connection, then Retry."
        case .childExit: "The model process stopped before the reply finished."
        case .providerFailure: NativeRuntimeFailurePresentation.genericFailure
        case .providerFailedWithoutOutput: "Fusion stopped this turn before it received a reply. Retry replaces it in the same chat."
        case .providerFailedWithoutReplayableContext: "Fusion stopped this turn before it received a reply. Attach the original files or notes again and resend here."
        case .toolArgumentsInvalid: NativeRuntimeFailurePresentation.message(code: "tool-call-invalid")
        case .toolInvalidStreak: NativeRuntimeFailurePresentation.invalidToolStreak
        case .userStopped: NativeRuntimeFailurePresentation.userStopped
        case .storageFailure: "Fusion could not save the response. Check the chat storage notice before retrying."
        case .storageLimit: "Fusion stopped this turn because the chat reached its storage limit."
        case .appRestart: "This response was interrupted while Fusion was closing or reopening."
        case nil: nil
        }
    }
}

struct ChatTerminalExecutionPresentation: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case cancelled, failed, interrupted }

    let kind: Kind
    let failureCode: NativeChatExecutionFailureCode?
    let isRetryEligible: Bool
    let detail: String?
    let failureDetails: String?
    let localNetworkSettingsAvailable: Bool
    let modelLimitsAvailable: Bool

    var title: String {
        if failureCode == .providerOutputIncomplete { return "Model server reached its output limit" }
        if failureCode == .providerStreamDisconnected { return "Connection lost during reply" }
        if failureCode == .providerConnectionFailedBeforeRequest { return "Could not connect" }
        return switch kind {
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        case .interrupted: "Interrupted"
        }
    }

    var systemImage: String {
        switch kind {
        case .cancelled: "xmark.circle"
        case .failed: "exclamationmark.triangle"
        case .interrupted: "pause.circle"
        }
    }

    var accessibilityLabel: String {
        "\(title) response.\(isRetryEligible ? " Retry available." : "")"
    }

    init?(execution: NativeChatExecutionRecord, isRetryEligible: Bool, contextLimitOverrideDetail: String? = nil) {
        switch execution.status {
        case .cancelled: kind = .cancelled
        case .error: kind = .failed
        case .interrupted: kind = .interrupted
        case .running, .complete: return nil
        }
        failureCode = execution.failureCode
        failureDetails = execution.failureDiagnostic?.details
        localNetworkSettingsAvailable = execution.failureCode == .providerConnectionFailedBeforeRequest &&
            execution.failureDiagnostic?.localNetworkEndpoint == true
        modelLimitsAvailable = execution.failureDiagnostic?.category == .contextExceeded
        self.isRetryEligible = isRetryEligible
        if localNetworkSettingsAvailable {
            detail = "macOS may be blocking Fusion's Local Network access. Check System Settings → Privacy & Security → Local Network, then Retry."
        } else if modelLimitsAvailable {
            detail = contextLimitOverrideDetail
                ?? NativeContextLimitErrorPresentation.message(
                    model: execution.modelID ?? "this model",
                    neededTokens: nil,
                    allowedTokens: nil,
                    provenance: nil
                )
        } else {
            detail = ChatSavedFailurePresentation.detail(for: execution.failureCode, diagnostic: execution.failureDiagnostic)
        }
    }
}

enum NativeChatTranscriptItem: Identifiable, Equatable, Sendable {
    enum ID: Hashable, Sendable {
        case message(UUID)
        case execution(String)
        case toolHistory(String)
        case skills(String)
        case inheritedResponse(UUID)
        case previousAttempts(UUID)
    }

    case message(NativeChatPaneMessage, metadata: ChatAssistantExecutionPresentation?)
    case toolHistory(id: String, rows: [ChatToolRowPresentation])
    /// The skills a reply was given, shown under it.
    case skills(id: String, uses: [NativeSkillUse])
    case terminal(id: String, presentation: ChatTerminalExecutionPresentation)
    case unfinished(id: ID, presentation: ChatUnfinishedResponsePresentation)
    case previousAttempts(id: UUID, attempts: [ChatPreviousAttemptPresentation])

    var id: ID {
        switch self {
        case .message(let message, _): .message(message.id)
        case .toolHistory(let id, _): .toolHistory(id)
        case .skills(let id, _): .skills(id)
        case .terminal(let id, _): .execution(id)
        case .unfinished(let id, _): id
        case .previousAttempts(let id, _): .previousAttempts(id)
        }
    }
}

enum NativeChatTranscriptPresenter {
    static func items(
        for thread: NativeChatThreadRecord,
        allowsRetry: Bool = true,
        includingReplacedAttempts: Bool = false
    ) -> [NativeChatTranscriptItem] {
        let retryTargetID = allowsRetry ? retryTargetMessageID(in: thread.messages) : nil
        let completedByAssistantID = Dictionary(uniqueKeysWithValues: thread.executions.compactMap {
            execution -> (UUID, NativeChatExecutionRecord)? in
            guard execution.status == .complete, let assistantID = execution.assistantMessageID else { return nil }
            return (assistantID, execution)
        })
        let terminalByUserID = Dictionary(uniqueKeysWithValues: thread.executions.compactMap {
            execution -> (UUID, NativeChatExecutionRecord)? in
            guard execution.status == .cancelled || execution.status == .error ||
                    execution.status == .interrupted else { return nil }
            return (execution.userMessageID, execution)
        })
        let snapshots = Dictionary(uniqueKeysWithValues: thread.responseStates.map { ($0.executionID, $0) })
        let inherited = Dictionary(uniqueKeysWithValues: thread.inheritedResponseContexts.map { ($0.userMessageID, $0) })
        let toolsByExecution = Dictionary(grouping: (thread.toolHistory?.records ?? []).filter { !$0.isSkillUse }, by: \.executionID)
        let skillsByExecution = Dictionary(grouping: (thread.toolHistory?.records ?? []).filter(\.isSkillUse), by: \.executionID)
            .mapValues(NativeSkillUse.named).filter { !$0.value.isEmpty }
        let executionsByUser = Dictionary(grouping: thread.executions, by: \.userMessageID)

        var result: [NativeChatTranscriptItem] = []
        result.reserveCapacity(thread.messages.count + terminalByUserID.count)
        let replaced: Set<UUID> = includingReplacedAttempts ? [] : thread.replacedRetryPromptIDs
        for record in thread.messages where !replaced.contains(record.id) {
            let legacyReasoning = record.role == .assistant && record.reasoning == nil
                ? NativeChatReasoningContent(record.content) : nil
            let message = NativeChatPaneMessage(
                id: record.id,
                role: record.role == .user ? .user : .assistant,
                content: legacyReasoning?.answer ?? record.content,
                fileAssistance: record.fileAssistance, memoryCitation: record.memoryCitation,
                reasoning: legacyReasoning?.reasoning ?? record.reasoning,
                hostedPresentation: record.hostedPresentation,
                localAttachments: record.localAttachments
            )
            let metadata = completedByAssistantID[record.id].flatMap { execution in
                ChatAssistantExecutionPresentation(execution: execution,
                    toolRecords: toolsByExecution[execution.executionID] ?? [])
            }
            result.append(.message(message, metadata: metadata))
            if let execution = completedByAssistantID[record.id], let uses = skillsByExecution[execution.executionID] {
                result.append(.skills(id: execution.executionID, uses: uses))
            }

            if record.role == .user {
                for execution in executionsByUser[record.id] ?? [] {
                    let tools = toolsByExecution[execution.executionID] ?? []
                    if !tools.isEmpty {
                        result.append(.toolHistory(
                            id: execution.executionID,
                            rows: tools.map { ChatToolRowPresentation(record: $0, executionStatus: execution.status) }
                        ))
                    }
                }
            }

            if record.role == .user,
               let execution = terminalByUserID[record.id],
               let presentation = ChatTerminalExecutionPresentation(
                   execution: execution,
                   isRetryEligible: retryTargetID == record.id
               ) {
                if let partial = ChatUnfinishedResponsePresentation(execution: execution, snapshot: snapshots[execution.executionID],
                    isRetryEligible: retryTargetID == record.id) {
                    result.append(.unfinished(id: .execution(execution.executionID), presentation: partial))
                } else {
                    result.append(.terminal(id: execution.executionID, presentation: presentation))
                }
                if let uses = skillsByExecution[execution.executionID] {
                    result.append(.skills(id: execution.executionID, uses: uses))
                }
            } else if record.role == .user, let context = inherited[record.id] {
                result.append(.unfinished(id: .inheritedResponse(record.id),
                    presentation: ChatUnfinishedResponsePresentation(context: context)))
            }
        }
        return result
    }

    static func volatileItems(messages: [NativeChatPaneMessage]) -> [NativeChatTranscriptItem] {
        messages.map { .message($0, metadata: nil) }
    }

    private static func retryTargetMessageID(in messages: [NativeChatMessageRecord]) -> UUID? {
        guard let last = messages.last else { return nil }
        if last.role == .user { return last.id }
        guard messages.count >= 2 else { return nil }
        let prior = messages[messages.count - 2]
        return prior.role == .user ? prior.id : nil
    }
}

/// Read-only history attached to the retried turn. It confers no grant or
/// authority to resume the old execution.
struct ChatPreviousAttemptPresentation: Identifiable, Equatable, Sendable {
    let id: UUID
    let status: String
    let text: String?
    let reasoning: String?
    let tools: [ChatToolRowPresentation]
    let commandsRan: Bool

    var warning: String? {
        commandsRan ? "Commands from the failed attempt already ran" : nil
    }
}
