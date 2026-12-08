import Foundation
import FusionCore

/// Chooses descriptive memory from an already profile-bound storage snapshot.
/// This pure operation does not read storage, grant tools, or start a provider.
struct NativeChatContextSelection {
    struct Rejected: Equatable, Sendable {
        let checkpointID: UUID
        let reason: NativeChatContextPlanningError
    }

    struct Result: Equatable, Sendable {
        let plan: NativeChatContextPlan
        let rejected: [Rejected]
    }

    /// Candidates use the store's insertion order: newest is last. Never trust a
    /// generated timestamp to choose which durable recording superseded another.
    /// Every attempt uses the same immutable thread, prompt, exclusions and budget.
    static func select(
        thread: NativeChatThreadRecord,
        candidates: [NativeChatContextCheckpoint],
        excludingPromptMessageID: UUID? = nil,
        prompt: String,
        budget: NativeChatContextBudget = .nativeDefault,
        planner: any NativeChatContextPlanning = NativeChatContextPlanner()
    ) throws -> Result {
        guard candidates.count <= NativeChatFolderCheckpointCodec.maximumCheckpointsPerThread else {
            throw NativeChatContextPlanningError.invalidCheckpoint
        }
        var rejected: [Rejected] = []
        for candidate in candidates.reversed() {
            do {
                return Result(plan: try planner.plan(
                    thread: thread, excludingPromptMessageID: excludingPromptMessageID,
                    prompt: prompt, checkpoint: candidate, retrievedContext: [], budget: budget
                ), rejected: rejected)
            } catch let error as NativeChatContextPlanningError {
                switch error {
                case .staleCheckpointBoundary, .staleCheckpointDigest, .invalidCheckpoint, .contextTooLarge:
                    rejected.append(Rejected(checkpointID: candidate.id, reason: error))
                case .invalidBudget, .invalidRetrievedContext, .projectionMismatch:
                    // Configuration and projector defects are not stale memory.
                    // Preserve their refusal instead of silently changing policy.
                    throw error
                }
            }
        }
        return Result(plan: try planner.plan(
            thread: thread, excludingPromptMessageID: excludingPromptMessageID,
            prompt: prompt, checkpoint: nil, retrievedContext: [], budget: budget
        ), rejected: rejected)
    }
}
