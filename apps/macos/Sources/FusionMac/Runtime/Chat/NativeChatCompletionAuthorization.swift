import Foundation
import FusionCore

/// Transient authority for one exact completion. Never encoded into history or
/// its receipt; an exact receipt replay proves an earlier commit, not a new one.
final class NativeChatCompletionAuthorization: Sendable {
    private let profileID: LocalProfileID
    private let mutationID: NativeChatMutationID
    private let digest: Data
    private let fence: NativeWorkspacePublicationFence

    init(profileID: LocalProfileID, owner: NativeChatRunOwner,
         mutationID: NativeChatMutationID, mutation: NativeChatStorageMutation,
         fence: NativeWorkspacePublicationFence) throws {
        guard mutation.kind == .completeExecution, mutation.threadID == owner.threadID,
              mutation.executionID == owner.requestID else { throw NativeRuntimeError.unsafeCapabilities }
        self.profileID = profileID; self.mutationID = mutationID
        self.digest = try mutation.payloadDigest(digestSchemaVersion: .currentV3)
        self.fence = fence
    }

    /// Identity is checked even for receipt replay. Revocation is checked only
    /// if the backend is about to make a new durable state transition.
    func validate(profileID: LocalProfileID, mutationID: NativeChatMutationID,
                  mutation: NativeChatStorageMutation) throws {
        guard self.profileID == profileID, self.mutationID == mutationID,
              mutation.kind == .completeExecution,
              try mutation.payloadDigest(digestSchemaVersion: .currentV3) == digest else {
            throw NativeRuntimeError.unsafeCapabilities
        }
    }

    var allowsPublication: Bool { fence.authorize(grantID: fence.grantID) }

    func performCommit<T>(_ commit: () throws -> T) throws -> T {
        try fence.performAuthorized(grantID: fence.grantID, operation: commit)
    }
}
