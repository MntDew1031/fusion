import Foundation

/// Validates the bounded schema 4 in-memory store used by service tests.
/// Folder storage validates its own metadata and append log separately.
enum NativeChatActiveLibraryValidation {
    static func validate(
        generation: UInt64, mutationReceiptFloor: UInt64,
        mutationReceipts: [NativeChatMutationReceipt], threads: [NativeChatThreadRecord]
    ) throws {
        guard threads.count <= NativeChatLibraryLimits.maximumThreads else { throw NativeChatLibraryError.threadLimit }
        guard threads.reduce(0, { $0 + $1.executions.count }) <= NativeChatLibraryLimits.maximumExecutionsTotal else {
            throw NativeChatLibraryError.executionLimit
        }
        guard threads.reduce(0, { $0 + $1.messages.count }) <= NativeChatLibraryLimits.maximumMessagesTotal else {
            throw NativeChatLibraryError.messageLimit
        }
        guard Set(threads.map(\.id)).count == threads.count else { throw NativeChatLibraryError.duplicateThreadID }
        let messageIDs = threads.flatMap { $0.messages.map(\.id) }
        guard Set(messageIDs).count == messageIDs.count else { throw NativeChatLibraryError.duplicateMessageID }
        let executionIDs = threads.flatMap { $0.executions.map(\.executionID) }
        guard Set(executionIDs).count == executionIDs.count else {
            throw NativeChatLibraryError.duplicateExecutionID
        }
        guard mutationReceipts.count <= NativeChatLibraryLimits.maximumMutationReceipts,
              Set(mutationReceipts.map(\.mutationID)).count == mutationReceipts.count,
              Set(mutationReceipts.map { $0.mutationID.sequence }).count == mutationReceipts.count else {
            throw NativeChatLibraryError.duplicateMutationReceipt
        }
        guard mutationReceipts.allSatisfy({
            $0.committedGeneration <= generation && $0.mutationID.sequence > mutationReceiptFloor
        }) else { throw NativeChatLibraryError.corrupt }
    }
}
