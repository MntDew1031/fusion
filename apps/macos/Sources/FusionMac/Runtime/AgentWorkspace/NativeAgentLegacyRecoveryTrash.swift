import Darwin
import Foundation

extension AgentWorkspaceRoot {
    private static let pendingTrashPrefix = ".fusion-legacy-trash-"

    private static func pendingTrashName(_ item: AgentWorkspaceMetadata) -> String {
        // The bound store supplies volume identity. Inode birth and generation
        // pin the quarantined entry across restarts and device-number changes.
        pendingTrashPrefix + NativeAgentRecoveryBinding.hash(
            "v1:\(item.inode):\(item.generation):\(item.birthSeconds):\(item.birthNanos)")
    }

    /// Older Git initialization left private stages without a recovery lock.
    /// When the old mutation lock exists, hold it while separating Git stages
    /// from the normal journals that still need the authenticated migration.
    func stageLegacyGitInitTrash(to recovery: AgentWorkspaceRoot,
                                 authorization: NativeWorkspacePublicationFence, grantID: String,
                                 validateStore: () throws -> Void) throws {
        guard try recoveryEntryExists(Self.recoveryArchiveName) else { return }
        let lockName = ".fusion-agent-recovery-lock"
        let legacyLock = try recoveryEntryExists(lockName) ? lockExistingLegacyRecovery() : nil
        let archive = try recoveryArchive(create: false)
        let archiveRoot = try AgentWorkspaceRoot(url: url.appendingPathComponent(Self.recoveryArchiveName, isDirectory: true))
        let archiveIdentity = try authenticateRecoveryArchive(archive)
        guard archiveIdentity.sameIdentity(as: archiveRoot.identity) else { throw NativeAgentMutationFailure.conflict }

        func validateSource() throws {
            try validate()
            try validateStore()
            _ = try authenticateRecoveryArchive(archive)
            if let legacyLock {
                try authenticateMutationDirectory(parent: descriptor.value, leaf: lockName, expected: legacyLock.metadata())
            } else {
                try requireAbsent(descriptor.value, lockName)
            }
        }

        let entries = try archiveRoot.entries(path: ".", includeRecovery: true)
        for entry in entries where entry.name.hasPrefix("git-init-") &&
            UUID(uuidString: String(entry.name.dropFirst("git-init-".count))) != nil {
            let stage = try AgentWorkspaceRoot(url: archiveRoot.url.appendingPathComponent(entry.name, isDirectory: true))
            try stage.validatePrivateRecoveryDirectory()
            let contents = try stage.entries(path: ".", includeRecovery: true)
            guard contents.isEmpty || (contents.count == 1 && contents[0].name == ".git" && contents[0].kind == "directory") else {
                throw NativeAgentMutationFailure.conflict
            }
            try recovery.stageLegacyTrash(from: archiveRoot, leaf: entry.name, identity: stage.identity,
                                         authorization: authorization, grantID: grantID) {
                try validateSource()
                try stage.validatePrivateRecoveryDirectory()
            }
        }
        if legacyLock == nil, try archiveRoot.entries(path: ".", includeRecovery: true).isEmpty {
            try recovery.stageLegacyTrash(from: self, leaf: Self.recoveryArchiveName, identity: archiveIdentity,
                                         authorization: authorization, grantID: grantID) {
                try validateSource()
                guard try archiveRoot.entries(path: ".", includeRecovery: true).isEmpty else {
                    throw NativeAgentMutationFailure.conflict
                }
            }
        }
    }

    /// Quarantine by inode on the same volume before asking macOS to recycle a
    /// path. A crash or unavailable Trash leaves the quarantined entry for retry.
    func stageLegacyTrash(from source: AgentWorkspaceRoot, leaf: String, identity: AgentWorkspaceMetadata,
                          authorization: NativeWorkspacePublicationFence, grantID: String,
                          validateSource: () throws -> Void) throws {
        let target = Self.pendingTrashName(identity)
        try authorization.performAuthorized(grantID: grantID) {
            try Task.checkCancellation()
            try validatePrivateRecoveryDirectory()
            try validateSource()
            try source.authenticateMutationDirectory(parent: source.descriptor.value, leaf: leaf, expected: identity)
            let flags = UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
            guard renameatx_np(source.descriptor.value, leaf, descriptor.value, target, flags) == 0,
                  fsync(source.descriptor.value) == 0, fsync(descriptor.value) == 0 else {
                throw NativeAgentMutationFailure.unavailable
            }
        }
    }

    func recycleStagedLegacyTrash(authorization: NativeWorkspacePublicationFence, grantID: String,
                                  recycle: (URL) throws -> Void) throws {
        let entries = try entries(path: ".", includeRecovery: true)
        for entry in entries where entry.name.hasPrefix(Self.pendingTrashPrefix) {
            try Task.checkCancellation()
            try validatePrivateRecoveryDirectory()
            let item = try AgentWorkspaceRoot(url: url.appendingPathComponent(entry.name, isDirectory: true))
            let info = try item.descriptor.metadata()
            guard entry.name == Self.pendingTrashName(info), info.owner == geteuid(),
                  info.device == identity.device, info.mode & 0o7022 == 0 else {
                throw NativeAgentMutationFailure.metadata
            }
            _ = try item.requirePlainMetadata(item.descriptor)
            try authenticateMutationDirectory(parent: descriptor.value, leaf: entry.name, expected: info)
            guard authorization.authorize(grantID: grantID) else { throw CancellationError() }
            try recycle(item.url)
        }
    }
}
