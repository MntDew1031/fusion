import Darwin
import Foundation

/// The sole syscall seam around the commit point. Production always supplies
/// the frozen no-follow, beneath-resolving atomic swap flags.
protocol ProjectFileWriteDescriptorExchanging: Sendable {
    func exchange(
        sourceParent: Int32,
        sourceLeaf: Data,
        transactionDirectory: Int32,
        stageLeaf: Data
    ) throws
}

struct ProjectFileWritePOSIXDescriptorExchanger:
    ProjectFileWriteDescriptorExchanging {
    func exchange(
        sourceParent: Int32,
        sourceLeaf: Data,
        transactionDirectory: Int32,
        stageLeaf: Data
    ) throws {
        let result = try ProjectFileWriteRecoveryStore.withTwoNames(
            sourceLeaf, stageLeaf
        ) { sourceName, stageName in
            Darwin.renameatx_np(
                sourceParent, sourceName,
                transactionDirectory, stageName,
                UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH))
        }
        guard result == 0 else { throw ProjectFileWriteRecoveryStore.failure() }
    }
}

/// T5's headless integration worker. It receives source bytes and commit
/// authority only through T1's synchronous coordinator accessor and derives
/// the recovery profile from that sealed source.
final class ProjectFileWriteCommitWorker: ProjectFileWriteWorking,
    @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    private let store: ProjectFileWriteRecoveryStore

    init(store: ProjectFileWriteRecoveryStore) {
        self.store = store
    }

    func execute(
        capability: ProjectFileWriteExecutionCapability,
        source: ProjectFileWriteSourceObservation,
        baseline: UnsafeRawBufferPointer,
        proposed: UnsafeRawBufferPointer
    ) throws {
        // This call occurs only after T2 observation and inside the one real
        // synchronous coordinator accessor.
        try capability.executePreparedSave(store: store)
    }

    var description: String { "ProjectFileWriteCommitWorker([redacted])" }
    var debugDescription: String { description }
}
