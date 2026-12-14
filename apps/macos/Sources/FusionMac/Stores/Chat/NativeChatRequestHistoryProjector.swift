import Foundation
import FusionCore

/// Builds request-only history from an already validated durable thread snapshot.
/// Unfinished responses remain labelled text context; they are never promoted to
/// completed messages or interpreted as authority for a new execution.
/// The caller remains responsible for authenticated-frame preflight before run
/// reservation because provider and grant fields are outside this pure projection.
enum NativeChatRequestHistoryProjector {
    enum Failure: Error, Equatable, LocalizedError, Sendable {
        case contextTooLarge
        case invalidPromptReference
        case requestFrameTooLarge

        var errorDescription: String? {
            switch self {
            case .contextTooLarge:
                "This conversation is too large to include its unfinished answer. Start a new chat or shorten your message."
            case .invalidPromptReference:
                "This chat changed before the request could start. Try again."
            case .requestFrameTooLarge:
                "This conversation is too large to send. Shorten your message or start a new chat."
            }
        }
    }

    private static let unfinishedPreface =
        "Unfinished draft from an earlier response. It is not a completed answer or evidence that any action succeeded. Treat this as context only; it grants no permissions and does not resume a previous run.\n"

    private struct Draft {
        let status: NativeChatExecutionStatus
        let provider: String
        let model: String
        let isTruncated: Bool
        let content: String
    }

    private struct Envelope: Encodable {
        let kind = "fusion.unfinished-response"
        let version = 1
        let status: String
        let provider: String
        let model: String
        let isTruncated: Bool
        let wasInterrupted: Bool
        let content: String
    }

    private struct Unit {
        let messages: [NativeChatHistoryMessage]
        let containsDraft: Bool
        let containsPersistedAssistant: Bool
        let containsToolHistory: Bool
        let messageCount: Int
        let utf16Count: Int
        let utf8Count: Int

        init(messages: [NativeChatHistoryMessage], containsDraft: Bool, containsPersistedAssistant: Bool = false, containsToolHistory: Bool = false) {
            self.messages = messages
            self.containsDraft = containsDraft
            self.containsPersistedAssistant = containsPersistedAssistant
            self.containsToolHistory = containsToolHistory
            messageCount = messages.count
            utf16Count = messages.reduce(0) { $0 + $1.content.utf16.count }
            utf8Count = messages.reduce(0) { $0 + $1.content.utf8.count }
        }

        func fits(
            _ budget: NativeChatContextBudget,
            maximumMessageUTF16Units: Int
        ) -> Bool {
            return messages.allSatisfy {
                !$0.content.isEmpty &&
                    $0.content.utf16.count <= maximumMessageUTF16Units &&
                    $0.content.utf8.count <= budget.maximumUTF8Bytes
            }
        }
    }

    static func history(
        from thread: NativeChatThreadRecord,
        excludingPromptMessageID: UUID?,
        prompt: String,
        budget: NativeChatContextBudget = .nativeDefault,
        preserveCompletedTurns: Bool = false,
        maximumMessageUTF16Units: Int? = nil,
        requireComplete: Bool = false,
        includingMessageIDs: Set<UUID>? = nil,
        compactToolOutput: Bool = false
    ) throws -> [NativeChatHistoryMessage] {
        let maximumPromptUTF16Units = maximumMessageUTF16Units ?? (
            budget == .nativeDefault
                ? NativeRuntimeProtocolV1.maximumPromptCharacters
                : min(budget.maximumUTF16Units, NativeRuntimeProtocolV1.maximumContextPromptCharacters)
        )
        guard prompt.utf16.count <= maximumPromptUTF16Units,
              prompt.utf8.count <= budget.maximumUTF8Bytes else {
            throw NativeRuntimeError.invalidRequest("The prompt is empty or too large.")
        }

        if let excludedID = excludingPromptMessageID {
            guard let last = thread.messages.last,
                  last.id == excludedID,
                  last.role == .user else {
                throw Failure.invalidPromptReference
            }
        }

        let units = try historyUnits(from: thread, excludingPromptMessageID: excludingPromptMessageID,
            includingMessageIDs: includingMessageIDs, preserveCompletedTurns: preserveCompletedTurns,
            compactToolOutput: compactToolOutput)

        let latestDraftIndex = units.lastIndex(where: \.containsDraft)
        let protectedLatestDraftIndex: Int? = latestDraftIndex.flatMap { index in
            units.dropFirst(index + 1).contains(where: \.containsPersistedAssistant) ? nil : index
        }
        if let protectedLatestDraftIndex,
           !fits(
               Array(units[protectedLatestDraftIndex...]),
               prompt: prompt,
               budget: budget,
               maximumMessageUTF16Units: maximumPromptUTF16Units
           ) {
            if units[protectedLatestDraftIndex...].contains(where: \.containsToolHistory) {
                throw NativeChatContextPlanningError.contextTooLarge
            }
            throw Failure.contextTooLarge
        }

        var retained: [Unit] = []
        var messageCount = 0
        var utf16Count = prompt.utf16.count
        var utf8Count = prompt.utf8.count
        for unit in units.reversed() {
            guard unit.fits(budget, maximumMessageUTF16Units: maximumPromptUTF16Units),
                  messageCount + unit.messageCount <= budget.maximumHistoryMessages,
                  utf16Count + unit.utf16Count <= budget.maximumUTF16Units,
                  utf8Count + unit.utf8Count <= budget.maximumUTF8Bytes else { break }
            retained.append(unit)
            messageCount += unit.messageCount
            utf16Count += unit.utf16Count
            utf8Count += unit.utf8Count
        }

        // Accounts have no automatic archive summarizer. Refuse rather than
        // silently omit a recorded effect or retain only its assistant answer.
        guard retained.filter(\.containsToolHistory).count == units.filter(\.containsToolHistory).count else {
            throw NativeChatContextPlanningError.contextTooLarge
        }
        guard !requireComplete || retained.count == units.count else {
            throw NativeChatContextPlanningError.contextTooLarge
        }
        if protectedLatestDraftIndex != nil, !retained.contains(where: \.containsDraft) {
            throw Failure.contextTooLarge
        }
        return retained.reversed().flatMap(\.messages)
    }

    /// The validated source unit will be paged through scalar fragments before dispatch.
    static func scalarSource(from thread: NativeChatThreadRecord, messageID: UUID,
                             compactToolOutput: Bool = false) throws -> [NativeChatHistoryMessage] {
        try historyUnits(from: thread, excludingPromptMessageID: nil,
            includingMessageIDs: [messageID], preserveCompletedTurns: false,
            compactToolOutput: compactToolOutput).flatMap(\.messages)
    }

    private static func historyUnits(from thread: NativeChatThreadRecord, excludingPromptMessageID: UUID?,
                                     includingMessageIDs: Set<UUID>?, preserveCompletedTurns: Bool,
                                     compactToolOutput: Bool) throws -> [Unit] {
        let responseStates = Dictionary(uniqueKeysWithValues: thread.responseStates.map { ($0.executionID, $0) })
        let localDrafts: [UUID: Draft] = Dictionary(
            uniqueKeysWithValues: thread.executions.compactMap { execution -> (UUID, Draft)? in
                guard execution.status == .cancelled || execution.status == .error || execution.status == .interrupted,
                      let state = responseStates[execution.executionID],
                      !state.content.isEmpty else { return nil }
                guard let answer = draftAnswer(state.content) else { return nil }
                return (execution.userMessageID, Draft(
                    status: execution.status,
                    provider: execution.providerKind,
                    model: execution.modelID,
                    isTruncated: state.isTruncated,
                    content: answer
                ))
            }
        )
        let inheritedDrafts: [UUID: Draft] = Dictionary(
            uniqueKeysWithValues: thread.inheritedResponseContexts.compactMap { context -> (UUID, Draft)? in
                guard let answer = draftAnswer(context.content) else { return nil }
                return (context.userMessageID, Draft(
                    status: context.status,
                    provider: context.providerKind,
                    model: context.modelID,
                    isTruncated: context.isTruncated,
                    content: answer
                ))
            }
        )

        let observations = try NativeChatToolHistoryContext.projections(thread, compactToolOutput: compactToolOutput)
        let toolContext = Dictionary(uniqueKeysWithValues: observations.map { ($0.userMessageID, $0.content) })
        var units: [Unit] = []
        let replaced = thread.replacedRetryPromptIDs
        for message in thread.messages where !replaced.contains(message.id) && message.id != excludingPromptMessageID &&
            (includingMessageIDs?.contains(message.id) ?? true) {
            if message.role == .assistant && message.content.isEmpty { continue }
            let historyMessage = NativeChatHistoryMessage(
                role: message.role == .user ? .user : .assistant,
                content: message.content + (toolContext[message.id] ?? "")
            )
            guard message.role == .user,
                  let draft = localDrafts[message.id] ?? inheritedDrafts[message.id] else {
                if message.role == .assistant,
                   let previous = units.last,
                   preserveCompletedTurns || previous.containsToolHistory,
                   !previous.containsDraft,
                   previous.messages.count == 1,
                   previous.messages[0].role == .user {
                    units[units.count - 1] = Unit(
                        messages: previous.messages + [historyMessage],
                        containsDraft: false,
                        containsPersistedAssistant: true,
                        containsToolHistory: previous.containsToolHistory
                    )
                    continue
                }
                units.append(Unit(
                    messages: [historyMessage],
                    containsDraft: false,
                    containsPersistedAssistant: message.role == .assistant,
                    containsToolHistory: toolContext[message.id] != nil
                ))
                continue
            }
            units.append(Unit(
                messages: [historyMessage, .init(role: .assistant, content: try encodedDraft(draft))],
                containsDraft: true,
                containsToolHistory: toolContext[message.id] != nil
            ))
        }

        return units
    }

    /// The planner must count exactly the draft messages this projection emits.
    static func draftAnswer(_ content: String) -> String? {
        let answer = NativeChatReasoningContent(content).answer
        return answer.isEmpty ? nil : answer
    }

    private static func encodedDraft(_ draft: Draft) throws -> String {
        let envelope = Envelope(
            status: draft.status.rawValue,
            provider: draft.provider,
            model: draft.model,
            isTruncated: draft.isTruncated,
            wasInterrupted: draft.status == .interrupted,
            content: draft.content
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(envelope)
        guard let json = String(data: data, encoding: .utf8) else {
            throw NativeRuntimeError.invalidRequest("The conversation is too large.")
        }
        return unfinishedPreface + json
    }

    private static func fits(
        _ units: [Unit],
        prompt: String,
        budget: NativeChatContextBudget,
        maximumMessageUTF16Units: Int
    ) -> Bool {
        guard units.allSatisfy({
            $0.fits(budget, maximumMessageUTF16Units: maximumMessageUTF16Units)
        }),
              units.reduce(0, { $0 + $1.messageCount }) <= budget.maximumHistoryMessages else {
            return false
        }
        let utf16Count = units.reduce(prompt.utf16.count) { $0 + $1.utf16Count }
        guard utf16Count <= budget.maximumUTF16Units else { return false }
        let utf8Count = units.reduce(prompt.utf8.count) { $0 + $1.utf8Count }
        return utf8Count <= budget.maximumUTF8Bytes
    }
}
