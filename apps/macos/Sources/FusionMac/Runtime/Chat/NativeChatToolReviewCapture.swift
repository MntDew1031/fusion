import Foundation
import FusionCore

/// Native prepared observations only. No raw file contents, credentials or grants are saved.
struct NativeChatToolReviewRequest: Sendable {
    let id: UUID
    let selection: ProjectSelectionContext
    let sessionEpoch: UUID
    let action: NativeChatToolReviewAction
    let approvalMode: NativeAgentApprovalMode
    let reason: NativeChatToolReviewReason
}

/// Bound by the chat owner, never by model-supplied IDs. Persistence is not permission.
struct NativeChatToolReviewBridge: Sendable {
    var chatID: UUID? = nil
    var turnID: String? = nil
    let prepare: @Sendable (NativeWorkspaceToolCall, NativeChatToolReviewRequest) async throws -> NativeChatToolReview
    let decide: @Sendable (NativeChatToolReview, NativeChatToolReviewDisposition) async throws -> Void
}
