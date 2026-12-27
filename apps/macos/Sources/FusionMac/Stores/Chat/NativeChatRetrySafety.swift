import Foundation
import FusionCore

/// Retrying resends the original prompt; saved tool effects are not rolled back.
/// Read-only calls need no extra review. Missing outcomes for any other tool
/// remain uncertain, even when its parent response was cancelled or failed.
enum NativeChatRetrySafety {
    /// Authenticated no-output or pre-request evidence permits explicit retry.
    /// This does not authorize automatic replay of an unknown POST outcome. Older generic failures remain
    /// ambiguous. The original attempt stays immutable in storage.
    static func emptyFailurePrompt(in thread: NativeChatThreadRecord) -> NativeChatMessageRecord? {
        guard let prompt = thread.messages.last,
              thread.executions.last?.userMessageID == prompt.id,
              thread.isKnownZeroOutputFailure(prompt.id) else { return nil }
        return prompt
    }

    static func unsentPrompt(in thread: NativeChatThreadRecord) -> NativeChatMessageRecord? {
        guard let prompt = emptyFailurePrompt(in: thread), thread.isRetryableZeroOutputPrompt(prompt.id) else { return nil }
        return prompt
    }

    static func requiresReview(thread: NativeChatThreadRecord, targetMessageID: UUID) -> Bool {
        let executions = Set(thread.executions.filter { $0.userMessageID == targetMessageID }.map(\.executionID))
        let readOnly = Set(["listDirectory", "readFile", "readFileRange", "searchFiles", NativeSkillUse.toolName])
        return thread.toolHistory?.records.contains {
            executions.contains($0.executionID) && !readOnly.contains($0.toolName) && $0.outcome?.status != .denied
        } ?? false
    }
}
