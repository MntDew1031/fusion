import Foundation
import FusionCore

/// Descriptive coverage analysis of a planned local context against durable conversation state.
///
/// This pure component provides honest accounting of message omissions in a `NativeChatContextPlan`:
/// it distinguishes messages already covered by a validated durable checkpoint from newly omitted
/// messages that represent an uncompacted gap.
///
/// Critical contract: `plan.omittedSourceMessageIDs` includes the checkpoint-covered prefix as well
/// as uncompacted omissions. Omission alone must NOT trigger repeated compaction when all omissions
/// are already checkpoint-covered.
///
/// This helper performs pure computation only. It contains no filesystem handle, workspace grant,
/// tool receipt, provider connection, or model/text authority. It does not replace final producer
/// currentness verification.
struct NativeChatContextCoverage: Equatable, Sendable {
    /// Message IDs in the durable thread that are covered by the plan's validated checkpoint,
    /// preserved in original source order. Empty if the plan has no checkpoint.
    let checkpointCoveredMessageIDs: [UUID]

    /// Message IDs omitted from the plan's retained history that are NOT covered by the checkpoint,
    /// preserved in original source order. These represent the exact uncompacted gap.
    let uncoveredMessageIDs: [UUID]

    /// Whether there are any omitted messages that have not yet been summarized into a checkpoint.
    var hasUncoveredOmissions: Bool {
        !uncoveredMessageIDs.isEmpty
    }

    /// Whether all omitted source messages are accounted for by the checkpoint (or none are omitted).
    var isFullyCovered: Bool {
        uncoveredMessageIDs.isEmpty
    }

    /// Total count of omitted messages across both checkpoint-covered and uncovered sets.
    var totalOmittedMessageCount: Int {
        checkpointCoveredMessageIDs.count + uncoveredMessageIDs.count
    }

    /// Descriptive accounting only. Never grants tool or runtime authority.
    var grantsToolAuthority: Bool { false }

    /// Memberwise initializer for explicit coverage records.
    init(
        checkpointCoveredMessageIDs: [UUID],
        uncoveredMessageIDs: [UUID]
    ) {
        self.checkpointCoveredMessageIDs = checkpointCoveredMessageIDs
        self.uncoveredMessageIDs = uncoveredMessageIDs
    }

    /// Evaluates coverage for an actual plan against an immutable thread and optional excluded prompt.
    ///
    /// - Parameters:
    ///   - plan: The context plan produced by `NativeChatContextPlanner`.
    ///   - thread: The immutable durable conversation record.
    ///   - excludingPromptMessageID: Optional message ID of the retry prompt being excluded from history.
    /// - Throws: `NativeChatContextPlanningError` if checkpoint provenance is stale or if plan attribution
    ///   is inconsistent with the durable thread.
    init(
        plan: NativeChatContextPlan,
        thread: NativeChatThreadRecord,
        excludingPromptMessageID: UUID? = nil
    ) throws {
        // Validate unique source messages in thread
        guard Set(thread.messages.map(\.id)).count == thread.messages.count else {
            throw NativeChatContextPlanningError.projectionMismatch
        }

        // Validate excluded prompt if provided: must be the last message and have .user role
        let eligibleSourceMessages: [NativeChatMessageRecord]
        if let excludedID = excludingPromptMessageID {
            guard let last = thread.messages.last,
                  last.id == excludedID,
                  last.role == .user else {
                throw NativeChatContextPlanningError.projectionMismatch
            }
            eligibleSourceMessages = Array(thread.messages.dropLast())
        } else {
            eligibleSourceMessages = thread.messages
        }

        let eligibleSourceIDs = eligibleSourceMessages.map(\.id)
        let eligibleSourceSet = Set(eligibleSourceIDs)

        // Validate checkpoint provenance if present
        let coveredIDs: [UUID]
        if let checkpoint = plan.checkpoint {
            guard checkpoint.threadID == thread.id,
                  checkpoint.sourceThreadRevision <= thread.revision,
                  let boundaryIndex = thread.messages.firstIndex(where: { $0.id == checkpoint.throughMessageID }) else {
                throw NativeChatContextPlanningError.staleCheckpointBoundary
            }
            if let excludedID = excludingPromptMessageID {
                guard let promptIndex = thread.messages.firstIndex(where: { $0.id == excludedID }),
                      boundaryIndex < promptIndex else {
                    throw NativeChatContextPlanningError.staleCheckpointBoundary
                }
            }
            guard try NativeChatContextCheckpoint.digest(
                thread: thread,
                throughMessageID: checkpoint.throughMessageID
            ) == checkpoint.sourceDigest else {
                throw NativeChatContextPlanningError.staleCheckpointDigest
            }
            coveredIDs = Array(thread.messages[...boundaryIndex].map(\.id))
        } else {
            coveredIDs = []
        }

        let retainedIDs = plan.retainedSourceMessageIDs
        let omittedIDs = plan.omittedSourceMessageIDs

        let retainedSet = Set(retainedIDs)
        let omittedSet = Set(omittedIDs)

        // Retained and omitted IDs must be unique
        guard retainedSet.count == retainedIDs.count,
              omittedSet.count == omittedIDs.count else {
            throw NativeChatContextPlanningError.projectionMismatch
        }

        // Retained and omitted must be disjoint
        guard retainedSet.isDisjoint(with: omittedSet) else {
            throw NativeChatContextPlanningError.projectionMismatch
        }

        // Retained and omitted must partition eligible source IDs exactly
        guard retainedSet.isSubset(of: eligibleSourceSet),
              omittedSet.isSubset(of: eligibleSourceSet),
              retainedSet.count + omittedSet.count == eligibleSourceIDs.count else {
            throw NativeChatContextPlanningError.projectionMismatch
        }

        // Must preserve original source order:
        // retained must match eligibleSourceIDs filtered by retainedSet
        // omitted must match eligibleSourceIDs filtered by omittedSet (source minus retained)
        let expectedRetained = eligibleSourceIDs.filter { retainedSet.contains($0) }
        let expectedOmitted = eligibleSourceIDs.filter { !retainedSet.contains($0) }

        guard retainedIDs == expectedRetained,
              omittedIDs == expectedOmitted else {
            throw NativeChatContextPlanningError.projectionMismatch
        }

        // Checkpoint-covered messages must all be in omittedSourceMessageIDs
        let coveredSet = Set(coveredIDs)
        guard coveredSet.isSubset(of: omittedSet) else {
            throw NativeChatContextPlanningError.projectionMismatch
        }

        self.checkpointCoveredMessageIDs = coveredIDs
        self.uncoveredMessageIDs = omittedIDs.filter { !coveredSet.contains($0) }
    }

    /// Evaluates coverage for an actual plan against an immutable thread and optional excluded prompt.
    static func evaluate(
        plan: NativeChatContextPlan,
        thread: NativeChatThreadRecord,
        excludingPromptMessageID: UUID? = nil
    ) throws -> NativeChatContextCoverage {
        try NativeChatContextCoverage(
            plan: plan,
            thread: thread,
            excludingPromptMessageID: excludingPromptMessageID
        )
    }
}
